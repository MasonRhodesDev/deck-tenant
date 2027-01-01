#!/usr/bin/env bash
# shellcheck disable=SC2329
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

write_stub "$work/bin/flatpak" "
if [ \"\$1\" = run ]; then
    readlink \"\$HOME/.var/app/$app\" > \"\$HOME/started\" || echo 'no link' > \"\$HOME/started\"
fi"
write_stub "$work/broken-mv/mv" 'echo "mv: broken" >&2; exit 1'
write_stub "$work/broken-ln/ln" 'echo "ln: broken" >&2; exit 1'
write_stub "$work/late-mv/mv" "
PATH=\${PATH#*:}
if mkdir \"\$HOME/raced\" 2>/dev/null; then
    [ -z \"\${RACE_ACCOUNT-}\" ] || sed -i \"s/\\\"[0-9]\{17\}\\\"/\\\"\$((76561197960265728 + RACE_ACCOUNT))\\\"/\" \"\$DECK_TENANT_LOGINUSERS\"
    \"\$HOME/.local/bin/tenant-example\" || touch \"\$HOME/race-refused\"
fi
mv \"\$@\" || exit
[ -z \"\${SKIP_FAILS-}\" ] || [ ! -L \"\${@: -2:1}\" ]"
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
    printf '"users" { "%s" { "MostRecent" "1" } }' "$((76561197960265728 + $1))" > "$DECK_TENANT_LOGINUSERS"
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

assert_second_launch_ran() {
    [ -d "$HOME/raced" ] && [ ! -e "$HOME/race-refused" ] || fail "the second launch did not start the app"
}

keeps_shared_file_when_another_launch_moves_it_first() {
    register --shared settings.json
    local own="$state/homes/42/.var/app/$app/settings.json"
    put "$state/shared/$app/settings.json" canonical
    put "$own" own
    PATH="$work/late-mv:$PATH" assert_starts_with_data_of 42
    assert_second_launch_ran
    [ ! -L "$own.local" ] && [ "$(cat "$own.local")" = own ] || fail "own file is gone"
    [ "$(cat "$own")" = canonical ] || fail "app does not see the shared file"
}

keeps_file_in_place_of_app_data_when_another_launch_moves_it_first() {
    register
    put "$data" file
    mkdir -p "$state/homes/42/.var/app/$app"
    PATH="$work/late-mv:$PATH" assert_starts_with_data_of 42
    assert_second_launch_ran
    [ ! -L "$data.pre-deck-tenant" ] && [ "$(cat "$data.pre-deck-tenant")" = file ] || fail "file is gone"
}

starts_when_a_skipped_move_is_an_error() {
    export SKIP_FAILS=1
    keeps_shared_file_when_another_launch_moves_it_first
}

keeps_both_files_when_another_account_shares_first() {
    register --shared settings.json
    local own="$state/homes/42/.var/app/$app/settings.json" other="$state/homes/43/.var/app/$app/settings.json"
    put "$own" from42
    put "$other" from43
    RACE_ACCOUNT=43 PATH="$work/late-mv:$PATH" "$launcher" 2> "$HOME/stderr" && fail "launcher did not refuse"
    assert_second_launch_ran
    grep -q "not starting $app, because $own " "$HOME/stderr" || fail "message does not name $own: $(cat "$HOME/stderr")"
    [ "$(cat "$own" "$other")" = $'from42\nfrom43' ] || fail "a file is gone: $(cat "$own" "$other")"
    log_in 42
    assert_starts_with_data_of 42
    [ "$(cat "$own.local" "$own")" = $'from42\nfrom43' ] || fail "the next start does not repair the shared file"
}

shell_characters_in_root() {
    # shellcheck disable=SC2016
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
    keeps_shared_file_when_another_launch_moves_it_first \
    keeps_file_in_place_of_app_data_when_another_launch_moves_it_first \
    starts_when_a_skipped_move_is_an_error \
    keeps_both_files_when_another_account_shares_first \
    shell_characters_in_root \
    relative_root \
    root_set_only_at_register; do
    set +e
    (set -e; enter_home "$name"; "$name")
    code=$?
    set -e
    if [ "$code" = 0 ]; then echo "ok: $name"; else echo "FAIL: $name"; failed=1; fi
done
exit "$failed"
