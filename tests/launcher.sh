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
mv "$@" || exit
[ -z "${SKIP_FAILS-}" ] || [ ! -e "${@: -2:1}" ]'
write_stub "$work/race/ln" '
PATH=${PATH/"${0%/*}:"/}
path="${@: -1}"
[ -z "${APP_RECREATES_DATA-}" ] || [ ! -s "$HOME/second-started" ] || [ -e "$path" ] || [ -L "$path" ] || mkdir "$path"
ln "$@"'
cat > "$work/race-in-set-aside" <<'HOOK'
set -T
trap '[ "${FUNCNAME[0]-}" != set_aside ] || race-at set_aside' DEBUG
HOOK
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
    "$launcher" 2> "$HOME/stderr" || fail "launcher exited with $?: $(cat "$HOME/stderr")"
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
    assert_contents_under "$state/homes/42" original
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
    grep -q "not starting $app, because $state cannot be locked" "$HOME/second-stderr" || fail "wrong message: $(cat "$HOME/second-stderr")"
}

shared_step_of_old_launcher_waits() {
    register
    put "$data/save" original
    race_at mv "SHORT_WAIT=1 timeout 10 '$deck_tenant' _shared $app 42 data/mods 9<&- 2> \"\$HOME/second-stderr\"
echo \$? > \"\$HOME/second-code\""
    assert_starts_with_data_of 42
    assert_race_ran
    [ "$(cat "$HOME/second-code")" = 1 ] || fail "_shared exited with $(cat "$HOME/second-code"), expected 1"
    grep -q "cannot be locked" "$HOME/second-stderr" || fail "wrong message: $(cat "$HOME/second-stderr")"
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
    root_set_only_at_register; do
    set +e
    (set -e; enter_home "$name"; "$name")
    code=$?
    set -e
    if [ "$code" = 0 ]; then echo "ok: $name"; else echo "FAIL: $name"; failed=1; fi
done
exit "$failed"
