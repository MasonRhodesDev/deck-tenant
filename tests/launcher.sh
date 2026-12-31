#!/usr/bin/env bash
set -euo pipefail

deck_tenant=$(readlink -f "${1:-$(dirname "$0")/../bin/deck-tenant}")
app=org.example.App
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

mkdir "$work/bin"
cat > "$work/bin/flatpak" <<STUB
#!$BASH
if [ "\$1" = run ]; then
    readlink "\$HOME/.var/app/$app" > "\$HOME/started" || echo "no link" > "\$HOME/started"
fi
STUB
chmod +x "$work/bin/flatpak"
export PATH="$work/bin:$PATH"
unset DECK_TENANT_ROOT XDG_CONFIG_HOME

new_home() {
    export HOME="$work/$1"
    export DECK_TENANT_LOGINUSERS="$HOME/loginusers.vdf"
    mkdir "$HOME"
    log_in 42
    "$deck_tenant" register --app-id "$app" --name Example > /dev/null
    launcher="$HOME/.local/bin/tenant-example"
}

log_in() {
    printf '"users" { "%s" { "MostRecent" "1" } }' "$((76561197960265728 + $1))" > "$DECK_TENANT_LOGINUSERS"
}

assert_started_with_data_of() {
    local want="$HOME/.local/share/deck-tenant/homes/$1/.var/app/$app" got
    got=$(cat "$HOME/started" 2>/dev/null || echo "not started")
    [ "$got" = "$want" ] || fail "$name: app data is '$got', expected '$want'"
}

name="first start without ~/.var/app"
new_home first
"$launcher"
assert_started_with_data_of 42
echo "ok: $name"

name="start after an account change"
log_in 43
"$launcher"
assert_started_with_data_of 43
echo "ok: $name"

name="app data cannot be linked"
new_home blocked
mkdir "$HOME/.var"
touch "$HOME/.var/app"
if "$launcher"; then fail "$name: launcher reported success"; fi
[ ! -e "$HOME/started" ] || fail "$name: app started without per-account data"
echo "ok: $name"

name="existing app data cannot be moved"
new_home unmovable
mkdir -p "$HOME/.var/app/$app" "$HOME/.local/share/deck-tenant/homes/42"
touch "$HOME/.local/share/deck-tenant/homes/42/.var"
if "$launcher"; then fail "$name: launcher reported success"; fi
[ ! -e "$HOME/started" ] || fail "$name: app started without per-account data"
echo "ok: $name"
