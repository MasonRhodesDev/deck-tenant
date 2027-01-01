# deck-tenant

**Per-app, per-Steam-account** data isolation for non-Steam apps on
Steam Deck / SteamOS.

Every Steam profile on a Deck runs as the one `deck` Linux user, so Discord,
Kodi, browsers, and emulators share a single login and state between family
members. SteamOS isolates only Steam's own per-account data — nothing else.
No existing tool fills this gap (Steam-account *switchers* exist; app-data
tenancy does not).

deck-tenant isolates exactly the apps that need it. A registered flatpak app
has its **entire `~/.var/app/<id>` symlink-swapped** to the active Steam
account's copy — complete state isolation (config, cache, data) with zero
app-internal path knowledge. `$HOME` is **never** overridden and nothing
outside the registered app dirs is symlinked: everything else on the device
(game installs, mods, ROM libraries, emulator state) has one canonical copy
by construction. Subpaths *inside* a registered app's dir that must stay
canonical across accounts — mod folders, game instances — are declared with
`--shared` at registration and symlink to one shared copy.

A full `$HOME` override was rejected by design: it SIGTRAPs zypak/Electron
flatpaks like Discord, whose portal-spawned children resolve paths from the
real home — and it silently forks anything ever launched under it (the mods
problem). Session plumbing (D-Bus, Wayland, PipeWire, portals) lives in
`$XDG_RUNTIME_DIR`, independent of all this, so display, audio, and keyring
integration are unaffected. The desktop session itself is never touched, and
Steam is explicitly refused tenancy: it is the application that *defines*
the active tenant (`loginusers.vdf` `MostRecent`).

## Install

Prebuilt packages come from the [`[mason]` pacman
repo](https://github.com/MasonRhodesDev/arch-repo). SteamOS is Arch-based, so
the Arch package is the main packaging target. The repo is also a Nix flake.
There is deliberately no RPM spec or COPR.

### Steam Deck / SteamOS (user-level pacman root, no sudo)

SteamOS's root filesystem is read-only and wiped on updates, so install into
a user-level pacman root (`~/.local/share/deck-pkgs`) — survives SteamOS
updates, and pacman gives real install/upgrade/uninstall with file tracking:

```sh
# one-time: a pacman config pointing at the [mason] repo and the user root
ROOT=~/.local/share/deck-pkgs
mkdir -p $ROOT/var/lib/pacman $ROOT/var/cache/pacman/pkg ~/.config/deck-pkgs
cat > ~/.config/deck-pkgs/pacman.conf <<EOF
[options]
Architecture = auto
CacheDir = $ROOT/var/cache/pacman/pkg

[mason]
# Import the signing key first: https://github.com/MasonRhodesDev/arch-repo#use-it
SigLevel = Required DatabaseRequired
Server = https://masonrhodesdev.github.io/arch-repo/x86_64
EOF

# install / upgrade (same command; pacman needs euid 0 → rootless userns).
# bash/python are host-provided on SteamOS but absent from this pacman root's
# db, so pacman must be told to assume them.
unshare -r pacman --config ~/.config/deck-pkgs/pacman.conf \
    --root $ROOT --dbpath $ROOT/var/lib/pacman \
    --assume-installed bash --assume-installed python \
    -Sy deck-tenant

# one-time per-user wiring: PATH snippet, guard units linked+enabled, and
# ExecStart drop-in overrides pointing the canonical units at this root
$ROOT/usr/bin/deck-tenant setup

# uninstall
unshare -r pacman --config ~/.config/deck-pkgs/pacman.conf \
    --root $ROOT --dbpath $ROOT/var/lib/pacman -R deck-tenant
```

### Arch Linux (regular system install)

Add the repo to `/etc/pacman.conf`:

```ini
[mason]
# Import the signing key first: https://github.com/MasonRhodesDev/arch-repo#use-it
SigLevel = Required DatabaseRequired
Server = https://masonrhodesdev.github.io/arch-repo/x86_64
```

```sh
sudo pacman -Sy deck-tenant
deck-tenant setup   # enables the per-user guard units
```

### Nix (x86_64-linux and aarch64-linux)

The repo is a flake:

```sh
nix build github:MasonRhodesDev/deck-tenant
nix profile install github:MasonRhodesDev/deck-tenant
```

Do not run `deck-tenant setup` for a Nix install. It supports only the Arch
package and exits with an error. After `nix profile install`, enable the guard
units from the profile instead:

```sh
mkdir -p ~/.config/systemd/user
ls ~/.nix-profile/lib/systemd/user/deck-tenant-* &&
    ln -sf ~/.nix-profile/lib/systemd/user/deck-tenant-* ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now deck-tenant-login.path \
    deck-tenant-steamwatch.path deck-tenant-steamwatch.service
```

If `ls` finds no files, your profile is in another place. With
`use-xdg-base-directories`, it is `~/.local/state/nix/profile`.

`systemctl --user disable` also removes the links from
`~/.config/systemd/user`. To enable the units again, run all the commands above.

The units follow the profile. After an update, log in again or run these
commands. The second one replaces a guard that still runs the old version:

```sh
systemctl --user daemon-reload
systemctl --user try-restart deck-tenant-steamwatch.service
```

On NixOS, add the flake as the input `deck-tenant`, then add this to the
configuration, where `package` is
`inputs.deck-tenant.packages.${system}.default` or `pkgs.deck-tenant` from
`overlays.default`:

```nix
environment.systemPackages = [ package ];
systemd.packages = [ package ];
systemd.user.targets.default.wants = [
  "deck-tenant-login.path"
  "deck-tenant-steamwatch.path"
  "deck-tenant-steamwatch.service"
];
```

`flatpak` must be on the `PATH` of the user services. The launchers that
`deck-tenant register` writes contain the Nix store path of the installed
version. After each update, run `deck-tenant register` again with the same
options for every registered app, before you collect garbage.

`nix develop` gives you the lint tools, and `nix flake check` builds the package
and runs the lints and the launcher test.

## Use

**Shared is the default; isolation is a per-app opt-in.** Register only apps
where per-account state actually matters (logins, DMs — e.g. Discord).
Everything unregistered runs against the one real home, so mods, libraries,
and config stay canonical for free. Don't register an app "just in case" —
each registration adds a wrapper, a guard entry, and a per-account fork of
the app's whole data dir.

```sh
# make an app per-account: launch wrapper + desktop-entry/URI shadow + guard
deck-tenant register --app-id com.discordapp.Discord --name Discord

# per-account app whose mods/instances must stay canonical: declare them
# --shared — those subpaths symlink to ONE copy shared by every account
deck-tenant register --app-id org.prismlauncher.PrismLauncher --name Minecraft \
    --shared data/PrismLauncher/instances

# ensure every Steam profile has a shortcut launching the wrapper (Steam closed)
deck-tenant-steam-sync

# what's running, and which tenant owns it
deck-tenant ps
```

## Pieces

Everything hangs off two Steam-owned files — no daemon, just path units:

```mermaid
flowchart TD
    subgraph steamfiles["Steam-owned files (Steam defines the tenant, is never one)"]
        login["~/.steam/steam/config/loginusers.vdf<br/>MostRecent = active tenant"]
        pidfile["~/.steam/steam.pid"]
    end

    subgraph units["systemd user path units"]
        lpath["deck-tenant-login.path"]
        spath["deck-tenant-steamwatch.path"]
    end

    subgraph guard["deck-tenant-guard"]
        handlelogin["handle-login (oneshot)"]
        watchsteam["watch-steam<br/>blocks on pidfd until Steam exits"]
    end

    subgraph state["~/.local/share/deck-tenant"]
        homes["homes/&lt;accountid&gt;/.var/app/&lt;app-id&gt;<br/>per-account app data"]
        shared["shared/&lt;app-id&gt;/&lt;rel&gt;<br/>canonical --shared subpaths"]
        procs["running/ — instance-id → owning tenant"]
        last["last-tenant"]
    end

    wrapper["registered flatpak wrapper:<br/>symlink-swap ~/.var/app/&lt;id&gt; to the active account's copy,<br/>_link links canonical subpaths too,<br/>then flatpak run under _track"]

    realhome["real ~ — everything unregistered:<br/>one canonical copy, never symlinked,<br/>$HOME never overridden"]

    login -- "PathModified" --> lpath
    pidfile -- "PathModified" --> spath
    lpath --> handlelogin
    spath -- "re-arms" --> watchsteam
    handlelogin -- "compare + update to detect account change" --> last
    handlelogin -- "account change: close other tenants' tracked processes,<br/>restart registered apps under new tenant" --> procs
    watchsteam -- "gamescope session end: close tenant processes<br/>(desktop-mode exit: no-op)" --> procs
    login -. "deck-tenant active → selects the account's app-data copy" .-> homes
    wrapper --> homes
    wrapper -- "mods, instances: one copy for every account" --> shared
    wrapper -- "_track: instance-id → tenant" --> procs
```

- **`deck-tenant`** — tenant detection (`active`), `register`/`unregister`,
  `list`. Per-account app data lives at
  `~/.local/share/deck-tenant/homes/<accountid>/.var/app/<app-id>`; the
  wrapper swaps `~/.var/app/<app-id>` to the active account's copy at launch.
- **`--shared` subpaths** — per-app canonical dirs inside a registered app's
  data dir (declared at registration, stored in `apps.tsv` col 4). The
  wrapper calls `deck-tenant _link` before every launch, which symlinks
  each subpath to the one copy under
  `~/.local/share/deck-tenant/shared/<app-id>/`. The first account that
  brings real data at a shared subpath seeds the canonical copy; a later
  account's own copy is set aside as `<path>.local`, or `<path>.local.2` and so on when
  that name is taken. It is not merged. Shared paths cannot be inside each other.
- **Process tracking** — every launch is ownership-tagged: flatpak instances
  are recorded (instance-id → tenant) by `deck-tenant _track`. `deck-tenant
  ps` lists them; the guard kills precisely by owner.
- **`deck-tenant-guard`** — fully event-driven, no daemon and no polling:
  a systemd path unit on `loginusers.vdf` delivers account changes
  (`handle-login`), and a path unit on `steam.pid` re-arms a watcher that
  blocks on a **pidfd** until Steam exits (`watch-steam` — kernel event, zero
  CPU). Gamescope session end closes all tenant-owned processes; an account
  change closes other tenants' processes and restarts registered apps under
  the new tenant; a desktop-mode Steam exit leaves everything alone.
- **`deck-tenant-steam-sync`** — byte-exact `shortcuts.vdf` editor: rewires
  direct-launch entries to the tenant wrapper (preserving appids/artwork) and
  creates missing ones so every profile can launch — and first-time
  sign-in to — each registered app. Also syncs grid artwork from a canonical
  store at `~/.config/deck-tenant/art/<appname>/{grid,poster,hero,logo,icon}.<ext>`
  into every profile's `config/grid/`, keyed to each shortcut's *current*
  appid — artwork survives appid churn (a shortcut re-added through Steam's
  UI gets a fresh appid, orphaning appid-keyed art) and lands automatically
  on newly linked accounts. Works for any shortcut with a matching art dir,
  registered or not. `--art-only` skips all `shortcuts.vdf` writes and is
  safe to run while Steam is up (grid files can be added live).

## Notes

- Per-account state lives in `~/.local/share/deck-tenant/homes/<accountid>`,
  canonical `--shared` copies in `~/.local/share/deck-tenant/shared/<app-id>`.
  Everything is user-level; SteamOS updates never touch it.
- Registered wrappers kill an instance left by another tenant before
  launching (single-instance apps would otherwise focus the previous
  tenant's session).
- A launcher does not start the app when it cannot link the data of the active
  account, when the account changes while it links, or when the Steam login file
  stays incomplete for 5 seconds. It prints the reason to stderr, so if an app
  does not open, run its launcher `~/.local/bin/tenant-<name>` in a terminal.
- A start checks the active account for the last time just before it runs the
  app. If the account changes after that and the same app is started again before
  the first one has opened its data, the first one can open the data of the new
  account. It can also create a directory in the moment without a link and run on
  that. The new start then refuses, and the next one keeps the directory as
  `.pre-deck-tenant`.
- The first account that starts an app takes over its existing data, but only
  while no account has its own copy. Other files and directories in the way are
  kept as
  `~/.var/app/<app-id>.pre-deck-tenant`, with a number added when that name is
  taken. Delete these copies when you no longer need them.
- If `~/.var/app/<app-id>` is a link that you made, for example to an SD card, the
  first start removes the link and prints its target. The data there stays where
  it is, but no account takes it over.
- When the state directory is on another file system, the first start copies the
  existing data and keeps the original as `.pre-deck-tenant`. If the copy stops
  half way, the original stays in place and the next start copies again.
- `deck-tenant unregister` leaves a copy of the data of the account that used the
  app last in `~/.var/app/<app-id>`, and prints which account that is. Every
  account that opens the app after that sees this data. When the app is
  registered again, each account gets its own copy back, and this data is kept as
  `.pre-deck-tenant`. Each cycle leaves one full copy.
- Launchers that an older version wrote do not have these checks. This command
  lists them. Run `deck-tenant register` again with the same options for each one:
  `grep -L _link ~/.local/bin/tenant-*`. When the login file is empty or not
  readable, such a launcher still starts the app, and can move existing data to
  `~/.local/share/deck-tenant/homes/.var/app/<app-id>`.
- With no Steam login (fresh device), the tenant is `default`.
