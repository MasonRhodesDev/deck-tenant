#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2329
set -euo pipefail

deck_tenant=$(readlink -f "${1:-$(dirname "$0")/../bin/deck-tenant}")
app=org.example.App
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
    echo "  $*" >&2
    exit 1
}

write_stub() {
    mkdir -p "$(dirname "$1")"
    printf '#!%s\n%s\n' "$BASH" "$2" > "$1"
    chmod +x "$1"
}

mapfile -t halves < <(printf '%s\n' /dev/shm "${TMPDIR:-/tmp}")
other_disk=
for dir in "${halves[@]}"; do
    [ "$(stat -c %d "$dir" 2>/dev/null || stat -c %d "$work")" = "$(stat -c %d "$work")" ] || { other_disk=$(mktemp -d -p "$dir"); break; }
done
trap 'chmod -R u+w "$work" ${other_disk:+"$other_disk"}; rm -rf "$work" ${other_disk:+"$other_disk"}' EXIT

write_stub "$work/bin/systemctl" 'exit 0'
write_stub "$work/bin/flatpak" '
if [ "$1" = run ]; then
    readlink "$HOME/.var/app/$2" > "${STARTED:-$HOME/started}" || echo "no link" > "${STARTED:-$HOME/started}"
    race-at app
fi'
write_stub "$work/bin/race-at" '
[ "${RACE_AT-}" = "$1" ] && mkdir "$HOME/raced" 2>/dev/null || exit 0
unset RACE_AT BASH_ENV
"$HOME/race"'
write_stub "$work/bin/flock" '
race-at flock
PATH=${PATH/"${0%/*}:"/}
if [ -n "${SHORT_WAIT-}" ] && [ "$1" = -w ]; then
    exec flock -w 0.2 "${@:3}"
fi
flock -n "${@: -1}" || { touch "$HOME/waiting"; flock "$@"; }'
write_stub "$work/bin/second-launch" '
unset RACE_AT BASH_ENV
export STARTED="$HOME/second-started"
{ "$HOME/.local/bin/tenant-example" 2> "$HOME/second-stderr"; echo $? > "$HOME/second-code"; } 9<&- > /dev/null &
for _ in {1..200}; do
    [ ! -s "$HOME/second-code" ] && [ ! -e "$HOME/waiting" ] || exit 0
    sleep 0.05
done'
write_stub "$work/bin/log-in" '
printf "\"users\" { \"%s\" { \"MostRecent\" \"1\" } }" "$((76561197960265728 + $1))" > "$DECK_TENANT_LOGINUSERS"'
write_stub "$work/race/mv" '
PATH=${PATH/"${0%/*}:"/}
race-at mv
[ ! -L "${@: -2:1}" ] || race-at link
mv "$@" || exit
[ -z "${SKIP_FAILS-}" ] || [ ! -e "${@: -2:1}" ]'
write_stub "$work/race/ln" '
PATH=${PATH/"${0%/*}:"/}
path="${@: -1}"
[ -z "${APP_RECREATES_DATA-}" ] || [ ! -s "$HOME/second-started" ] || [ -e "$path" ] || [ -L "$path" ] || mkdir "$path"
[ "$1" != -sT ] || race-at ln
[ "$1" != -sT ] || [ ! -L "$path" ] || race-at link
ln "$@"'
cat > "$work/race-in-set-aside" <<'HOOK'
set -T
trap '[ "${FUNCNAME[0]-}" != set_aside ] || race-at set_aside' DEBUG
HOOK
for tool in cp mv; do
    write_stub "$work/full-disk/$tool" '
mkdir -p "${@: -1}"
cp "${@: -2:1}/save" "${@: -1}/"
[ -z "${KILLED-}" ] || kill -9 "$PPID"
echo "No space left on device" >&2
exit 1'
done
sed -i 's|^cp |PATH=${PATH/"${0%/*}:"/} cp |' "$work"/full-disk/*
write_stub "$work/stopped-copy/cp" '
PATH=${PATH/"${0%/*}:"/}
cp "$@"
[ -z "${KILLED-}" ] || kill -9 "$PPID"
exit 1'
write_stub "$work/slow-copy/cp" '
PATH=${PATH/"${0%/*}:"/}
race-at cp
cp "$@"'
write_stub "$work/broken-mv/mv" 'echo "mv: broken" >&2; exit 1'
write_stub "$work/broken-ln/ln" 'echo "ln: broken" >&2; exit 1'
export PATH="$work/bin:$PATH"
unset DECK_TENANT_ROOT XDG_CONFIG_HOME

enter_home() {
    export HOME="$work/homes/$1"
    export DECK_TENANT_LOGINUSERS="$HOME/loginusers.vdf"
    mkdir -p "$HOME"
    cd "$HOME"
    data="$HOME/.var/app/$app"
    state="$HOME/.local/share/deck-tenant"
    launcher="$HOME/.local/bin/tenant-example"
    log_in 42
}

register() {
    "$deck_tenant" register --app-id "$app" --name Example "$@" > /dev/null
}

log_in() {
    log-in "$1"
}

put() {
    mkdir -p "$(dirname "$1")"
    echo "$2" > "$1"
}

assert_starts_with_data_of() {
    local want="$state/homes/$1/.var/app/$app" got
    rm -f "$HOME/started"
    "$launcher" 2> "$HOME/stderr" || fail "launcher exited with $?: $(cat "$HOME/stderr")"
    got=$(cat "$HOME/started" 2>/dev/null || echo "not started")
    [ "$got" = "$want" ] || fail "app data is '$got', expected '$want'"
    [ -d "$data" ] || fail "app data link is dangling"
}

assert_refuses_naming() {
    local code=0
    rm -f "$HOME/started"
    "$launcher" 2> "$HOME/stderr" || code=$?
    [ ! -e "$HOME/started" ] || fail "app started"
    [ "$code" = 1 ] || fail "launcher exited with $code, expected 1"
    [[ $(grep "not starting $app" "$HOME/stderr") == *"$1"* ]] || fail "message does not name $1: $(cat "$HOME/stderr")"
}

assert_contents_under() {
    local dir="$1" want got; shift
    want=$(printf '%s\n' "$@" | sort)
    got=$(find "$dir" -name save -type f -exec cat {} + | sort)
    [ "$got" = "$want" ] || fail "files under $dir hold '${got//$'\n'/ }', expected '${want//$'\n'/ }'"
}

first_start_without_var_app() {
    register
    assert_starts_with_data_of 42
}

start_after_account_change() {
    register
    assert_starts_with_data_of 42
    log_in 43
    assert_starts_with_data_of 43
}

refuses_when_parent_is_a_file() {
    register
    put "$HOME/.var/app" file
    assert_refuses_naming "$data"
}

refuses_when_account_directory_cannot_be_created() {
    register
    put "$data/save" original
    put "$state/homes/42/.var" file
    assert_refuses_naming "$data"
    assert_contents_under "$HOME/.var" original
}

refuses_when_existing_data_cannot_be_moved() {
    register
    put "$data/save" original
    mkdir -p "$state/homes/42/.var/app/$app"
    PATH="$work/broken-mv:$PATH" assert_refuses_naming "$data"
    [ "$(ls "$data")" = save ] || fail "launcher changed the existing data: $(ls "$data")"
}

adopts_existing_data_after_a_failed_move() {
    register
    put "$data/save" original
    PATH="$work/broken-mv:$PATH" assert_refuses_naming "$data"
    assert_starts_with_data_of 42
    [ "$(cat "$data/save")" = original ] || fail "app does not see its existing data"
}

concurrent_first_starts() {
    register
    put "$data/save" original
    local pids=() pid
    for _ in {1..20}; do
        "$launcher" 2>> "$HOME/stderr" &
        pids+=($!)
    done
    for pid in "${pids[@]}"; do
        wait "$pid" || fail "a launcher refused: $(grep 'not starting' "$HOME/stderr")"
    done
    assert_starts_with_data_of 42
    [ "$(cat "$data/save")" = original ] || fail "app does not see its existing data"
}

starts_when_link_is_right_and_cannot_be_written() {
    register
    assert_starts_with_data_of 42
    PATH="$work/broken-ln:$PATH" assert_starts_with_data_of 42
    log_in 43
    PATH="$work/broken-ln:$PATH" assert_refuses_naming "$data"
}

repeated_unregister_and_register() {
    register
    assert_starts_with_data_of 42
    local cycle
    for cycle in 1 2 3 4; do
        "$deck_tenant" unregister "$app" > /dev/null
        put "$data/save" "cycle$cycle"
        register
        assert_starts_with_data_of 42
    done
    assert_contents_under "$HOME/.var/app" cycle1 cycle2 cycle3 cycle4
}

shared_path_with_earlier_local_copies() {
    register --shared data/mods
    local mods="$state/homes/42/.var/app/$app/data/mods"
    put "$state/shared/$app/data/mods/save" canonical
    put "$mods/save" newest
    put "$mods.local/save" older
    put "$mods.local/mods/save" oldest
    assert_starts_with_data_of 42
    [ "$(readlink "$mods")" = "$state/shared/$app/data/mods" ] || fail "$mods is not linked to the shared copy"
    assert_contents_under "$state/homes/42" newest older oldest
    assert_contents_under "$state/shared" canonical
}

refuses_when_own_copy_of_shared_path_cannot_be_moved() {
    register --shared data/mods
    local mods="$state/homes/42/.var/app/$app/data/mods"
    put "$state/shared/$app/data/mods/save" canonical
    put "$mods/save" own
    PATH="$work/broken-mv:$PATH" assert_refuses_naming "$mods"
    [ "$(ls "$mods")" = save ] || fail "launcher changed the own copy: $(ls "$mods")"
}

shared_file() {
    register --shared settings.json
    local own="$state/homes/42/.var/app/$app/settings.json" other="$state/homes/43/.var/app/$app/settings.json"
    put "$own" from42
    assert_starts_with_data_of 42
    assert_starts_with_data_of 42
    log_in 43
    put "$other" from43
    assert_starts_with_data_of 43
    [ "$(cat "$own" "$other")" = $'from42\nfrom42' ] || fail "accounts do not share the file: $(cat "$own" "$other")"
    [ "$(cat "$other.local")" = from43 ] || fail "own copy of account 43 is gone"
    log_in 44
    assert_starts_with_data_of 44
    [ "$(cat "$data/settings.json")" = from42 ] || fail "account 44 does not get the shared file"
}

keeps_shared_file_when_it_cannot_be_moved() {
    register --shared settings.json
    local own="$state/homes/42/.var/app/$app/settings.json"
    put "$own" own
    PATH="$work/broken-mv:$PATH" assert_refuses_naming "$own"
    [ ! -L "$own" ] && [ "$(cat "$own")" = own ] || fail "own file is gone"
    assert_starts_with_data_of 42
    [ "$(cat "$data/settings.json")" = own ] || fail "app does not see its own file"
}

keeps_shared_file_when_shared_directory_cannot_be_created() {
    register --shared cfg/settings.json
    local own="$state/homes/42/.var/app/$app/cfg/settings.json"
    put "$own" own
    put "$state/shared/$app" file
    assert_refuses_naming "$own"
    [ ! -L "$own" ] && [ "$(cat "$own")" = own ] || fail "own file is gone"
}

keeps_file_in_place_of_app_data() {
    register
    put "$data" file
    put "$state/homes/42/.var" file
    assert_refuses_naming "$data"
    [ ! -L "$data" ] && [ "$(cat "$data")" = file ] || fail "file is gone"
}

race_at() {
    export RACE_AT="$1" PATH="$work/race:$PATH"
    write_stub "$HOME/race" "$2"
}

assert_race_ran() {
    [ -d "$HOME/raced" ] || fail "nothing ran at $RACE_AT"
    unset RACE_AT BASH_ENV
}

assert_second_launch_starts_with_data_of() {
    local want="$state/homes/$1/.var/app/$app"
    assert_race_ran
    for _ in {1..200}; do [ ! -s "$HOME/second-code" ] || break; sleep 0.05; done
    [ "$(cat "$HOME/second-code")" = 0 ] || fail "the second launch refused: $(cat "$HOME/second-stderr")"
    [ "$(cat "$HOME/second-started")" = "$want" ] || fail "the second launch started with $(cat "$HOME/second-started")"
}

assert_file() {
    [ ! -L "$1" ] && [ "$(cat "$1")" = "$2" ] || fail "$1 is not the file with '$2'"
}

two_launches_with_own_shared_file() {
    register --shared settings.json
    local own="$state/homes/42/.var/app/$app/settings.json"
    put "$state/shared/$app/settings.json" canonical
    put "$own" own
    race_at mv second-launch
    assert_starts_with_data_of 42
    assert_second_launch_starts_with_data_of 42
    assert_file "$own.local" own
    [ "$(cat "$own")" = canonical ] || fail "app does not see the shared file"
}

two_launches_with_file_in_place_of_app_data() {
    register
    put "$data" file
    mkdir -p "$state/homes/42/.var/app/$app"
    race_at mv second-launch
    assert_starts_with_data_of 42
    assert_second_launch_starts_with_data_of 42
    assert_file "$data.pre-deck-tenant" file
}

two_launches_with_backup_name_picked_late() {
    register
    put "$data/save" original
    mkdir -p "$state/homes/42/.var/app/$app"
    race_at set_aside second-launch
    export BASH_ENV="$work/race-in-set-aside" APP_RECREATES_DATA=1
    assert_starts_with_data_of 42
    assert_second_launch_starts_with_data_of 42
    assert_file "$data.pre-deck-tenant/save" original
    [ ! -e "$data.pre-deck-tenant.2" ] || fail "the link was moved to a backup name"
}

launch_while_account_changes() {
    race_at mv "log-in 43; second-launch"
    assert_refuses_naming "account 42"
    assert_second_launch_starts_with_data_of 43
}

assert_accounts_are_separate() {
    local id
    for id in 42 43; do
        [ ! -L "$state/homes/$id/.var/app/$app" ] || fail "data of account $id is a link to $(readlink "$state/homes/$id/.var/app/$app")"
        log_in "$id"
        assert_starts_with_data_of "$id"
    done
}

two_accounts_without_copies() {
    register
    put "$data/save" original
    launch_while_account_changes
    assert_accounts_are_separate
    assert_contents_under "$state/homes/42" original
    [ ! -e "$state/homes/43/.var/app/$app/save" ] || fail "account 43 has the data of account 42"
}

two_accounts_when_the_second_has_a_copy() {
    register
    put "$data/save" original
    put "$state/homes/43/.var/app/$app/save" from43
    launch_while_account_changes
    assert_accounts_are_separate
    [ -z "$(find "$state/homes/42" -name save)" ] || fail "account 42 took over data without an owner"
    assert_contents_under "$HOME/.var/app" original
    assert_contents_under "$state/homes/43" from43
}

two_accounts_with_own_shared_file() {
    register --shared settings.json
    local own="$state/homes/42/.var/app/$app/settings.json" other="$state/homes/43/.var/app/$app/settings.json"
    put "$own" from42
    put "$other" from43
    launch_while_account_changes
    [ "$(cat "$own" "$other")" = $'from42\nfrom42' ] || fail "accounts do not share the file: $(cat "$own" "$other")"
    assert_file "$other.local" from43
}

refuses_when_account_changes_before_linking() {
    register
    put "$state/homes/42/.var/app/$app/save" from42
    race_at flock "log-in 43; second-launch"
    assert_refuses_naming "account 42"
    assert_second_launch_starts_with_data_of 43
    [ "$(readlink "$data")" = "$state/homes/43/.var/app/$app" ] || fail "link points to $(readlink "$data")"
}

refuses_while_another_launch_links() {
    register
    put "$data/save" original
    race_at mv 'export SHORT_WAIT=1 STARTED="$HOME/second-started"
timeout 10 "$HOME/.local/bin/tenant-example" 9<&- 2> "$HOME/second-stderr"
echo $? > "$HOME/second-code"'
    assert_starts_with_data_of 42
    assert_race_ran
    [ "$(cat "$HOME/second-code")" = 1 ] || fail "the second launch exited with $(cat "$HOME/second-code"), expected 1"
    [ ! -e "$HOME/second-started" ] || fail "the second launch started the app"
    grep -q "not starting $app, because another start, register or unregister" "$HOME/second-stderr" || fail "wrong message: $(cat "$HOME/second-stderr")"
}

shared_step_of_old_launcher_waits() {
    register
    put "$data/save" original
    race_at mv "SHORT_WAIT=1 timeout 10 '$deck_tenant' _shared $app 42 data/mods 9<&- 2> \"\$HOME/second-stderr\"
echo \$? > \"\$HOME/second-code\""
    assert_starts_with_data_of 42
    assert_race_ran
    [ "$(cat "$HOME/second-code")" = 1 ] || fail "_shared exited with $(cat "$HOME/second-code"), expected 1"
    grep -q "another start, register or unregister" "$HOME/second-stderr" || fail "wrong message: $(cat "$HOME/second-stderr")"
}

running_app_does_not_block_another_start() {
    register
    race_at app "SHORT_WAIT=1 second-launch"
    assert_starts_with_data_of 42
    assert_second_launch_starts_with_data_of 42
}

keeps_backup_made_without_the_lock() {
    register --shared settings.json
    local own="$state/homes/42/.var/app/$app/settings.json" canon="$state/shared/$app/settings.json"
    put "$canon" canonical
    put "$own" own
    race_at mv "mv '$own' '$own.local'; ln -s '$canon' '$own'"
    assert_starts_with_data_of 42
    assert_race_ran
    assert_file "$own.local" own
    [ "$(cat "$own")" = canonical ] || fail "app does not see the shared file"
}

starts_when_a_skipped_move_is_an_error() {
    export SKIP_FAILS=1
    keeps_backup_made_without_the_lock
}

keeps_shared_copy_made_without_the_lock() {
    register --shared settings.json
    local own="$state/homes/42/.var/app/$app/settings.json" canon="$state/shared/$app/settings.json"
    put "$own" from42
    race_at mv "echo from43 > '$canon'"
    assert_refuses_naming "$own"
    assert_race_ran
    assert_file "$own" from42
    assert_file "$canon" from43
    assert_starts_with_data_of 42
    assert_file "$own.local" from42
    [ "$(cat "$own")" = from43 ] || fail "the next start does not repair the shared file"
}

shell_characters_in_root() {
    state="$HOME/"'a "b" $HOME `touch pwned` $(touch pwned)'
    DECK_TENANT_ROOT="$state" register --shared data/mods
    assert_starts_with_data_of 42
    [ ! -e "$HOME/pwned" ] || fail "launcher ran a command from the path"
    [ -d "$data/data/mods" ] || fail "shared path is missing"
}

relative_root() {
    state="$HOME/tenants"
    DECK_TENANT_ROOT=tenants register
    mkdir elsewhere
    cd elsewhere
    assert_starts_with_data_of 42
}

root_set_only_at_register() {
    state="$HOME/tenants"
    DECK_TENANT_ROOT="$state" register --shared data/mods
    assert_starts_with_data_of 42
    [ "$(readlink "$data/data/mods")" = "$state/shared/$app/data/mods" ] || fail "shared path is not in $state"
}

unregister() {
    "$deck_tenant" unregister "$app" > /dev/null
}

keeps_file_that_appears_at_a_wrong_link() {
    register --shared settings.json
    local own="$state/homes/42/.var/app/$app/settings.json"
    put "$state/shared/$app/settings.json" canonical
    mkdir -p "$(dirname "$own")"
    ln -s elsewhere "$own"
    race_at link "rm -f '$own'; echo late > '$own'"
    "$launcher" 2> "$HOME/stderr" || true
    assert_race_ran
    assert_starts_with_data_of 42
    assert_contents "$(dirname "$own")" late
    [ "$(cat "$own")" = canonical ] || fail "app does not see the shared file"
}

keeps_file_that_appears_after_account_change() {
    register
    assert_starts_with_data_of 42
    log_in 43
    race_at link "rm -f '$data'; echo late > '$data'"
    "$launcher" 2> "$HOME/stderr" || true
    assert_race_ran
    assert_starts_with_data_of 43
    assert_contents "$HOME/.var/app" late
}

keeps_file_that_appears_before_the_new_link() {
    register
    assert_starts_with_data_of 42
    log_in 43
    race_at ln "rm -f '$data'; echo late > '$data'"
    assert_refuses_naming "$data"
    assert_race_ran
    assert_file "$data" late
    assert_starts_with_data_of 43
    assert_contents "$HOME/.var/app" late
}

assert_contents() {
    grep -rqsx "$2" "$1" || fail "no file under $1 holds '$2'"
}

next_account_does_not_take_over_after_unregister() {
    register
    put "$data/save" from42
    assert_starts_with_data_of 42
    unregister
    assert_file "$data/save" from42
    log_in 43
    register
    assert_starts_with_data_of 43
    [ ! -e "$data/save" ] || fail "account 43 has the data of account 42"
    assert_contents_under "$state/homes" from42
    assert_contents_under "$HOME/.var/app" from42
}

start_during_unregister() {
    register
    put "$data/save" from42
    assert_starts_with_data_of 42
    log_in 43
    [ -z "${1-}" ] || put "$state/homes/43/.var/app/$app/save" from43
    cp "$launcher" "$HOME/kept-launcher"
    sed -i 's|\.local/bin/tenant-example|kept-launcher|' "$work/bin/second-launch"
    race_at cp second-launch
    PATH="$work/slow-copy:$PATH" unregister
    assert_race_ran
    for _ in {1..200}; do [ ! -s "$HOME/second-code" ] || break; sleep 0.05; done
    grep -rqs from42 "$state/homes/43" && fail "account 43 has the data of account 42"
    [ "$(cat "$HOME/second-code")" = 1 ] || fail "the start of an unregistered app exited with $(cat "$HOME/second-code")"
    grep -q "not starting $app, because it is not registered" "$HOME/second-stderr" || fail "wrong message: $(cat "$HOME/second-stderr")"
    assert_file "$data/save" from42
    assert_contents_under "$state/homes/42" from42
    [ -z "${1-}" ] || assert_contents_under "$state/homes/43" from43
}

start_during_unregister_without_own_copy() {
    start_during_unregister
}

start_during_unregister_with_own_copy() {
    start_during_unregister own
}

unregister_keeps_everything_when_the_copy_fails() {
    register
    put "$data/save" from42
    put "$data/zz/save" second
    assert_starts_with_data_of 42
    local code=0
    PATH="$work/full-disk:$PATH" unregister 2> "$HOME/stderr" || code=$?
    [ "$code" = 1 ] || fail "unregister exited with $code, expected 1"
    grep -q "not unregistering $app" "$HOME/stderr" || fail "wrong message: $(cat "$HOME/stderr")"
    assert_starts_with_data_of 42
    assert_contents_under "$state/homes/42" from42 second
    unregister
    assert_contents_under "$HOME/.var/app" from42 second
}

move_to_another_file_system_stops_half_way() {
    [ -n "$other_disk" ] || fail "this case needs /dev/shm or TMPDIR on another file system"
    state="$other_disk/tenants"
    DECK_TENANT_ROOT="$state" register
    put "$data/save" original
    put "$data/zz/save" second
    PATH="$work/full-disk:$PATH" assert_refuses_naming "$data"
    assert_contents_under "$data" original second
    KILLED=1 PATH="$work/full-disk:$PATH" "$launcher" 2> /dev/null && fail "the killed start succeeded"
    assert_contents_under "$data" original second
    assert_starts_with_data_of 42
    assert_contents_under "$data/" original second
    assert_contents_under "$state" original second
}

put_read_only() {
    put "$1/save" original
    put "$1/ro/save" second
    chmod 555 "$1/ro"
}

assert_read_only_copy() {
    assert_contents_under "$1/" original second
    [ "$(stat -c %a "$1/ro")" = 555 ] || fail "$1/ro has mode $(stat -c %a "$1/ro")"
}

copies_read_only_directory_again_after_a_stop() {
    [ -n "$other_disk" ] || fail "this case needs /dev/shm or TMPDIR on another file system"
    state="$other_disk/read-only"
    DECK_TENANT_ROOT="$state" register
    put_read_only "$data"
    KILLED=1 PATH="$work/stopped-copy:$PATH" "$launcher" 2> /dev/null && fail "the killed start succeeded"
    PATH="$work/stopped-copy:$PATH" assert_refuses_naming "$data"
    [ -z "$(find "$state" -name '*partial*')" ] || fail "the partial copy stays"
    assert_read_only_copy "$data"
    assert_starts_with_data_of 42
    assert_read_only_copy "$data"
    assert_read_only_copy "$data.pre-deck-tenant"
}

unregisters_read_only_directory_after_a_stop() {
    register
    assert_starts_with_data_of 42
    put_read_only "$data"
    (KILLED=1 PATH="$work/stopped-copy:$PATH" unregister) 2> /dev/null && fail "the killed unregister succeeded"
    unregister
    [ ! -L "$data" ] || fail "app data is still a link"
    assert_read_only_copy "$data"
    assert_read_only_copy "$state/homes/42/.var/app/$app"
}

without_disk_space() {
    (trap '' XFSZ; ulimit -f 0; "$@" 2>&1)
}

keeps_app_list_when_it_cannot_be_written() {
    local list="$HOME/.config/deck-tenant/apps.tsv" before out
    register
    "$deck_tenant" register --app-id org.example.Two --name Two > /dev/null
    before=$(cat "$list")
    out=$(without_disk_space "$deck_tenant" register --app-id org.example.Three --name Three) && fail "register succeeded"
    [[ $out == *"not registering org.example.Three"* ]] || fail "wrong message: $out"
    [ "$(cat "$list")" = "$before" ] || fail "register changed the list: $(cat "$list")"
    assert_starts_with_data_of 42
    out=$(without_disk_space "$deck_tenant" unregister org.example.Two) && fail "unregister succeeded"
    [[ $out == *"org.example.Two stays in the list"* ]] || fail "wrong message: $out"
    [ "$(cat "$list")" = "$before" ] || fail "unregister changed the list: $(cat "$list")"
    "$deck_tenant" unregister org.example.Two > /dev/null
    unregister
    [ ! -s "$list" ] || fail "the list still holds $(cat "$list")"
}

keeps_other_app_when_ids_differ_only_by_a_dot() {
    local list="$HOME/.config/deck-tenant/apps.tsv" other=org-example.App
    "$deck_tenant" register --app-id "$other" --name Other > /dev/null
    register
    [ "$(cut -f1 "$list")" = "$other"$'\n'"$app" ] || fail "after register the list holds $(cut -f1 "$list")"
    "$HOME/.local/bin/tenant-other" 2> "$HOME/stderr" || fail "the other app refused: $(cat "$HOME/stderr")"
    unregister
    [ "$(cut -f1 "$list")" = "$other" ] || fail "after unregister the list holds $(cut -f1 "$list")"
    [ ! -e "$launcher" ] || fail "the launcher of $app stays"
    "$HOME/.local/bin/tenant-other" 2> "$HOME/stderr" || fail "the other app refused: $(cat "$HOME/stderr")"
}

names_the_target_of_a_removed_link() {
    register
    put "$HOME/card/save" original
    mkdir -p "$HOME/.var/app"
    ln -s "$HOME/card" "$data"
    assert_starts_with_data_of 42
    grep -qF "removed the link $data to $HOME/card" "$HOME/stderr" || fail "wrong message: $(cat "$HOME/stderr")"
    assert_file "$HOME/card/save" original
    log_in 43
    assert_starts_with_data_of 43
    [ ! -s "$HOME/stderr" ] || fail "message at a normal account change: $(cat "$HOME/stderr")"
}

starts_while_login_file_is_rewritten() {
    register
    race_at flock ': > "$DECK_TENANT_LOGINUSERS"
(sleep 0.5; log-in 42) 9<&- > /dev/null 2>&1 &'
    assert_starts_with_data_of 42
    assert_race_ran
    printf '"users" { "76561197960265770" { "PersonaName" "a}b' > "$DECK_TENANT_LOGINUSERS"
    (sleep 0.5; log-in 42) &
    assert_starts_with_data_of 42
    [ ! -e "$state/homes/default" ] || fail "the start used the account default"
}

refuses_when_login_file_stays_incomplete() {
    register
    : > "$DECK_TENANT_LOGINUSERS"
    local code=0
    "$launcher" 2> "$HOME/stderr" || code=$?
    [ "$code" = 1 ] && [ ! -e "$HOME/started" ] || fail "launcher exited with $code"
    grep -q "$DECK_TENANT_LOGINUSERS" "$HOME/stderr" || fail "wrong message: $(cat "$HOME/stderr")"
    [ ! -e "$state/homes/default" ] || fail "the start used the account default"
}

guard_ignores_incomplete_login_file() {
    local guard="${deck_tenant%/*}/deck-tenant-guard"
    "$guard" handle-login
    : > "$DECK_TENANT_LOGINUSERS"
    "$guard" handle-login > /dev/null 2>&1 || true
    [ "$(cat "$state/last-tenant")" = 42 ] || fail "the guard saw account '$(cat "$state/last-tenant")'"
}

active_account_in_complete_files() {
    local got
    printf '"users"\n{\n"76561197960265770" { "PersonaName" "a}b{\\"" "MostRecent" "1" }\n}\n' > "$DECK_TENANT_LOGINUSERS"
    got=$("$deck_tenant" active); [ "$got" = 42 ] || fail "got '$got' for a name with braces"
    printf '"users"\n{\n}\n' > "$DECK_TENANT_LOGINUSERS"
    got=$("$deck_tenant" active); [ "$got" = default ] || fail "got '$got' without accounts"
    rm "$DECK_TENANT_LOGINUSERS"
    got=$("$deck_tenant" active); [ "$got" = default ] || fail "got '$got' without a file"
}

assert_register_rejects() {
    local want="$1" code=0; shift
    "$deck_tenant" register "$@" > /dev/null 2> "$HOME/stderr" || code=$?
    [ "$code" = 2 ] || fail "register exited with $code for: $*"
    grep -q -- "$want" "$HOME/stderr" || fail "wrong message: $(cat "$HOME/stderr")"
    [ ! -e "$HOME/.local/bin" ] && [ ! -e "$HOME/.config" ] || fail "register wrote files for: $*"
}

register_rejects_shared_paths_inside_each_other() {
    local example=(--app-id "$app" --name Example)
    assert_register_rejects "inside" "${example[@]}" --shared data --shared data/mods
    assert_register_rejects "inside" "${example[@]}" --shared data/mods --shared ./data/
    assert_register_rejects "relative path" "${example[@]}" --shared .
    assert_register_rejects "relative path" "${example[@]}" --shared ''
    register --shared data/mods --shared data/mods2
    assert_starts_with_data_of 42
}

shared_path_inside_an_earlier_one() {
    register --shared data
    put "$data/data/mods/save" canonical
    assert_starts_with_data_of 42
    register --shared data/mods
    assert_starts_with_data_of 42
    assert_starts_with_data_of 42
    assert_file "$data/data/mods/save" canonical
}

register_rejects_line_breaks() {
    assert_register_rejects "--name" --app-id "$app" --name $'Example\ntouch pwned #'
    assert_register_rejects "--app-id" --app-id "$app"$'\ntouch pwned #' --name Example
    assert_register_rejects "--app-id" --app-id ../../evil --name Example
    assert_register_rejects "--shared" --app-id "$app" --name Example --shared $'a\nb'
}

lock_message_names_the_cause() {
    register
    write_stub "$HOME/bin/flock" 'echo "flock: broken" >&2; exit 127'
    PATH="$HOME/bin:$PATH" assert_refuses_naming "cannot be locked"
    ! grep -qi "another start" "$HOME/stderr" || fail "message names another start: $(cat "$HOME/stderr")"
}

link_checks_its_arguments() {
    local args code
    register
    for args in "" "$app" "../../evil 42" "org.example.Other 42"; do
        code=0
        # shellcheck disable=SC2086
        "$deck_tenant" _link $args 2> "$HOME/stderr" || code=$?
        [ "$code" = 1 ] || fail "_link $args exited with $code"
        grep -q "deck-tenant: not starting" "$HOME/stderr" || fail "wrong message: $(cat "$HOME/stderr")"
    done
    [ ! -e "$HOME/evil" ] && [ ! -L "$HOME/evil" ] || fail "_link made a link outside the app data"
}

desktop_entry_quotes_the_launcher() {
    "$deck_tenant" register --app-id "$app" --name '100% $x "q" `b` \z' > /dev/null
    local want="Exec=\"$HOME"'/.local/bin/tenant-100%%-\\$x-\\"q\\"-\\`b\\`-\\\\z" %U'
    grep -qxF -- "$want" "$HOME/.local/share/applications/$app.desktop" || fail "got $(grep ^Exec "$HOME/.local/share/applications/$app.desktop"), expected $want"
}

failed=0
for name in \
    first_start_without_var_app \
    start_after_account_change \
    refuses_when_parent_is_a_file \
    refuses_when_account_directory_cannot_be_created \
    refuses_when_existing_data_cannot_be_moved \
    adopts_existing_data_after_a_failed_move \
    concurrent_first_starts \
    starts_when_link_is_right_and_cannot_be_written \
    repeated_unregister_and_register \
    shared_path_with_earlier_local_copies \
    refuses_when_own_copy_of_shared_path_cannot_be_moved \
    shared_file \
    keeps_shared_file_when_it_cannot_be_moved \
    keeps_shared_file_when_shared_directory_cannot_be_created \
    keeps_file_in_place_of_app_data \
    two_launches_with_own_shared_file \
    two_launches_with_file_in_place_of_app_data \
    two_launches_with_backup_name_picked_late \
    two_accounts_without_copies \
    two_accounts_when_the_second_has_a_copy \
    two_accounts_with_own_shared_file \
    refuses_when_account_changes_before_linking \
    refuses_while_another_launch_links \
    shared_step_of_old_launcher_waits \
    running_app_does_not_block_another_start \
    keeps_backup_made_without_the_lock \
    starts_when_a_skipped_move_is_an_error \
    keeps_shared_copy_made_without_the_lock \
    shell_characters_in_root \
    relative_root \
    root_set_only_at_register \
    keeps_file_that_appears_at_a_wrong_link \
    keeps_file_that_appears_after_account_change \
    keeps_file_that_appears_before_the_new_link \
    next_account_does_not_take_over_after_unregister \
    start_during_unregister_without_own_copy \
    start_during_unregister_with_own_copy \
    unregister_keeps_everything_when_the_copy_fails \
    move_to_another_file_system_stops_half_way \
    copies_read_only_directory_again_after_a_stop \
    unregisters_read_only_directory_after_a_stop \
    keeps_app_list_when_it_cannot_be_written \
    keeps_other_app_when_ids_differ_only_by_a_dot \
    names_the_target_of_a_removed_link \
    starts_while_login_file_is_rewritten \
    refuses_when_login_file_stays_incomplete \
    guard_ignores_incomplete_login_file \
    active_account_in_complete_files \
    register_rejects_shared_paths_inside_each_other \
    shared_path_inside_an_earlier_one \
    register_rejects_line_breaks \
    lock_message_names_the_cause \
    link_checks_its_arguments \
    desktop_entry_quotes_the_launcher; do
    set +e
    (set -e; enter_home "$name"; "$name")
    code=$?
    set -e
    if [ "$code" = 0 ]; then echo "ok: $name"; else echo "FAIL: $name"; failed=1; fi
done
exit "$failed"
