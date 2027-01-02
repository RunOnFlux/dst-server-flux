#!/bin/bash
# Unit tests: the pure decisions in flux-lib.sh, and fluxdst.py (tests/test_fluxdst.py). No
# Docker, no Steam, no game. Run from anywhere.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

# shellcheck source=scripts/flux-lib.sh
FLUX_LOG="" source scripts/flux-lib.sh

pass=0
fail=0
check() { # description, expected, actual
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n  expected: [%s]\n  actual:   [%s]\n' "$1" "$2" "$3"
  fi
}
status() { "$@" >/dev/null 2>&1; echo $?; }

# --- Inputs ------------------------------------------------------------------------------------
check "11000 is a port" "11000" "$(flux_valid_port 11000)"
check "a leading zero is not octal" "9999" "$(flux_valid_port 09999)"
check "port 80 is refused" "1" "$(status flux_valid_port 80)"
check "a word is not a port" "1" "$(status flux_valid_port abc)"
check "caves default on" "0" "$(status flux_caves_enabled '')"
check "caves off" "1" "$(status flux_caves_enabled false)"
check "caves on" "0" "$(status flux_caves_enabled TRUE)"
check "a Klei token is a token" "0" "$(status flux_valid_token 'pds-g^KU_abc12345^1^AbCdEfGhIjKl0123=')"
check "a sentence is not a token" "1" "$(status flux_valid_token 'paste your token here please')"
check "a short word is not a token" "1" "$(status flux_valid_token abc)"
check "the fingerprint is not the token" "1" "$(status test "$(flux_token_fingerprint ABC)" = ABC)"

# --- The Klei token in the log -------------------------------------------------------------------
check "an invalid token is read off the log" "E_INVALID_TOKEN" "$(flux_token_error '[00:00:03]: [200] Account Failed (6): "E_INVALID_TOKEN"')"
check "other lines are not" "1" "$(status flux_token_error '[00:00:01]: Token retrieved from: /x/cluster_token.txt')"
check "an invalid token is a refusal" "0" "$(status flux_token_refused E_INVALID_TOKEN)"
check "an expired token is a refusal" "0" "$(status flux_token_refused E_EXPIRED_TOKEN)"
check "a server error is not a refusal" "1" "$(status flux_token_refused E_SERVER_ERROR)"

# --- Restarts ----------------------------------------------------------------------------------
check "old restarts age out" "900 950" "$(flux_restarts_in_window 1000 200 100 700 900 950)"
check "a planned restart is not counted" "1" "$(status flux_restart_counts 'planned: a game update (build 1 -> 2)')"
check "a crash is counted" "0" "$(status flux_restart_counts 'Caves ended on its own (exit 139)')"
check "the scheduled restart marker is a planned one" "1" "$(status flux_restart_counts 'planned: scheduled restart at 05:00')"
check "05:00 is minute 300" "300" "$(flux_restart_minute_of_day 05:00)"
check "5:07 is minute 307" "307" "$(flux_restart_minute_of_day 5:07)"
check "00:08 is not octal" "8" "$(flux_restart_minute_of_day 00:08)"
check "24:00 is refused" "1" "$(status flux_restart_minute_of_day 24:00)"
check "05:60 is refused" "1" "$(status flux_restart_minute_of_day 05:60)"
check "empty means no restart" "1" "$(status flux_restart_minute_of_day '')"
check "a cron line is refused" "1" "$(status flux_restart_minute_of_day '0 5 * * *')"
check "an hour ahead" "3600" "$(flux_seconds_until 300 240 0)"
check "the seconds already past count" "3570" "$(flux_seconds_until 300 240 30)"
check "earlier today means tomorrow" "82800" "$(flux_seconds_until 300 360 0)"
check "due this very minute means tomorrow" "86370" "$(flux_seconds_until 300 300 30)"
check "warning defaults to 5" "5" "$(flux_warn_minutes '')"
check "warning is capped at 30" "30" "$(flux_warn_minutes 90)"
check "warning 08 is not octal" "8" "$(flux_warn_minutes 08)"
check "a non-number warning is 5" "5" "$(flux_warn_minutes soon)"
check "keeps the newest" $'c\nd' "$(flux_files_to_prune 2 a b c d)"

# --- Updates -----------------------------------------------------------------------------------
info=$'"343050"\n{\n\t"depots"\n\t{\n\t\t"branches"\n\t\t{\n\t\t\t"public"\n\t\t\t{\n\t\t\t\t"buildid"\t\t"25643504"\n\t\t\t\t"timeupdated"\t\t"1791641878"\n\t\t\t}\n\t\t\t"beta"\n\t\t\t{\n\t\t\t\t"buildid"\t\t"99"\n\t\t\t}\n\t\t}\n\t}\n}'
check "the public build id" "25643504" "$(flux_public_buildid <<<"${info}")"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
printf '"AppState"\n{\n\t"appid"\t\t"343050"\n\t"buildid"\t\t"25643504"\n}\n' >"${tmp}/m.acf"
check "the installed build id" "25643504" "$(flux_installed_buildid "${tmp}/m.acf")"
check "no manifest, no build" "" "$(flux_installed_buildid "${tmp}/none.acf")"

# --- The console -------------------------------------------------------------------------------
check "a line break becomes a space" "print(1) print(2)" "$(flux_console_line $'print(1)\nprint(2)')"
check "control characters go" "c_save()" "$(flux_console_line $'c_\x01save()')"
FLUX_DATA_DIR=/d FLUX_CLUSTER=Cluster_1
check "the shard log" "/d/Cluster_1/Caves/server_log.txt" "$(flux_shard_log Caves)"
check "the shard console" "/tmp/flux-console-caves" "$(flux_console_fifo Caves)"

# --- the game's log files: links out of the synced volume ----------------------------------------
gl="$(mktemp -d)"
mkdir -p "${gl}/Master" && echo old >"${gl}/Master/server_chat_log.txt"
flux_log_off_sync "${gl}/Master/server_chat_log.txt" "${gl}/local/chat.txt"
check "the game's log is a link to the local file" "${gl}/local/chat.txt" "$(readlink "${gl}/Master/server_chat_log.txt")"
check "the older log was moved there" "old" "$(cat "${gl}/local/chat.txt")"
flux_log_off_sync "${gl}/Master/server_chat_log.txt" "${gl}/local/chat.txt"
check "a second run changes nothing" "old" "$(cat "${gl}/local/chat.txt")"
rm "${gl}/Master/server_chat_log.txt" && echo restored >"${gl}/Master/server_chat_log.txt" && touch -d '1999-01-01' "${gl}/Master/server_chat_log.txt"
flux_log_off_sync "${gl}/Master/server_chat_log.txt" "${gl}/local/chat.txt"
check "an older restored log does not land after the newer lines" "old" "$(cat "${gl}/local/chat.txt")"
check "it is kept as its own file, nothing is deleted" "restored" "$(cat "${gl}/local/chat.txt".old-*)"
flux_log_off_sync "${gl}/Caves/server_log.txt" "${gl}/local/Caves/server_log.txt"
echo new >>"${gl}/Caves/server_log.txt"
check "a shard with no folder yet gets the link, and writing goes through" "new" "$(cat "${gl}/local/Caves/server_log.txt")"
echo keep >"${gl}/Master/a" && : >"${gl}/file"
flux_log_off_sync "${gl}/Master/a" "${gl}/file/a"
check "a target that cannot be made leaves the log where it was" "keep" "$(cat "${gl}/Master/a")"
rm -rf "${gl}"

# --- the link comes first; what cannot move waits for a later start ------------------------------
mt="$(mktemp -d)"
mkdir -p "${mt}/v" && echo first >"${mt}/v/a.log"
FLUX_MOVE_SPARE_KB=999999999999 flux_log_off_sync "${mt}/v/a.log" "${mt}/local/a.log"
check "without room the link is made all the same" "${mt}/local/a.log first" "$(readlink "${mt}/v/a.log") $(cat "${mt}"/v/a.log.old-*)"
echo game >>"${mt}/v/a.log"
rm "${mt}/v/a.log" && echo second >"${mt}/v/a.log"
FLUX_MOVE_SPARE_KB=999999999999 flux_log_off_sync "${mt}/v/a.log" "${mt}/local/a.log"
check "leftovers of several starts all survive" "first second" "$(cat "${mt}"/v/a.log.old-* | sort | tr '\n' ' ' | sed 's/ $//')"
flux_log_off_sync "${mt}/v/a.log" "${mt}/local/a.log"
check "with room they move, each its own file" "first game second" "$(cat "${mt}"/local/a.log* | sort | tr '\n' ' ' | sed 's/ $//')"
check "the newer lines keep the log's name" "game" "$(cat "${mt}/local/a.log")"
check "and nothing is left on the synced volume" "a.log" "$(ls "${mt}/v")"
rm -rf "${mt}"

# --- backups: one dated ahead of this clock never rotates out, or holds back, the ones made here ----
bk="$(mktemp -d)"
for i in 1 2; do : >"${bk}/20990101-00000${i}-Cluster_1.tar.gz" && touch -d '2099-01-01' "${bk}/20990101-00000${i}-Cluster_1.tar.gz"; done
for i in 1 2 3; do : >"${bk}/20200101-00000${i}-Cluster_1.tar.gz" && touch -d '2001-01-01' "${bk}/20200101-00000${i}-Cluster_1.tar.gz"; done
flux_prune "${bk}" '*-Cluster_1.tar.gz' 2
check "the newest two by name stay, and the ones dated ahead beside them" "20200101-000002 20200101-000003 20990101-000001 20990101-000002" \
  "$(find "${bk}" -type f -printf '%f\n' | sed 's/-Cluster_1.*//' | sort | tr '\n' ' ' | sed 's/ $//')"
rm -f "${bk:?}"/*
for i in 1 2 3; do : >"${bk}/2020010${i}-000000-Cluster_1.tar.gz" && touch -d "2020-01-0${i}" "${bk}/2020010${i}-000000-Cluster_1.tar.gz"; done
touch "${bk}/20200101-000000-Cluster_1.tar.gz"
flux_prune "${bk}" '*-Cluster_1.tar.gz' 2
check "an old archive copied in today is not the first to go" "20200101 20200103" \
  "$(find "${bk}" -type f -printf '%f\n' | sed 's/-000000-Cluster_1.*//' | sort | tr '\n' ' ' | sed 's/ $//')"
: >"${bk}/mine-Cluster_1.tar.gz" && touch -d '2019-01-01' "${bk}/mine-Cluster_1.tar.gz"
flux_prune "${bk}" '*-Cluster_1.tar.gz' 1
check "one somebody named by hand is still never pruned" "0" "$(status test -f "${bk}/mine-Cluster_1.tar.gz")"
: >"${bk}/2026-12-31-before-caves-Cluster_1.tar.gz" && touch -d '2019-01-01' "${bk}/2026-12-31-before-caves-Cluster_1.tar.gz"
flux_prune "${bk}" '*Cluster_1.tar.gz' 1
check "nor one whose hand-given name starts with a digit" "0" "$(status test -f "${bk}/2026-12-31-before-caves-Cluster_1.tar.gz")"
rm -rf "${bk}"

# backup_world, taken from the supervisor (which cannot be sourced), on a small cluster.
bk="$(mktemp -d)"
mkdir -p "${bk}/d/Cluster_1/Master/save" "${bk}/b" && echo world >"${bk}/d/Cluster_1/Master/save/s"
touch -d '2099-01-01' "${bk}/b/20990101-000000-Cluster_1.tar.gz"
# shellcheck disable=SC2030,SC2034  # the variables are read by the eval-ed function
run_backup() { # $1 = shell text run first (a stand-in)
  (
    eval "$(sed -n '/^backup_world() {/,/^}/p' scripts/flux-entrypoint.sh)"
    eval "$1"
    d="${bk}/d" c="${bk}/d/Cluster_1" FLUX_CLUSTER=Cluster_1 FLUX_BACKUP_DIR="${bk}/b" FLUX_BACKUP_KEEP=5 FLUX_LOG=""
    backup_world test
  )
}
made() { find "${bk}/b" -name '20[0-8]*-Cluster_1.tar.gz' | wc -l; }
run_backup '' >/dev/null
check "a backup dated ahead does not make a new one wait" "1" "$(made)"

# tar ends with 1 when a file changed while it was read (the game is running): the archive is kept.
rm -f "${bk}/b"/*
out="$(run_backup 'tar() { command tar "$@"; return 1; }')"
check "an archive of files that changed while read is kept, with a warning" "1 1" "$(made) $(grep -c 'WARN backup (test)' <<<"${out}")"
# A file that got shorter while it was read is padded with zeros in the archive: that one is not kept.
rm -f "${bk}/b"/*
out="$(run_backup 'tar() { command tar "$@"; echo "tar: s: File shrank by 5 bytes; padding with zeros" >&2; return 1; }')"
check "an archive with a file that shrank is not kept" "0 1 0" "$(made) $(grep -c 'WARN backup (test) failed' <<<"${out}") $(find "${bk}/b" -name '*.part' | wc -l)"
rm -f "${bk}/b"/*
run_backup 'tar() { command tar "$@"; return 2; }' >/dev/null
check "a failed tar leaves nothing" "0" "$(find "${bk}/b" -type f | wc -l)"
rm -rf "${bk}"

# update_watch with SKIP_UPDATE: the server files are never updated, so a newer build must not restart
# it. A mod update still does.
uw="$(mktemp -d)"
# $1 = what stale-mods answers. The third sleep ends a watch that found nothing to restart for.
# shellcheck disable=SC2030,SC2034,SC2329  # the stand-ins and variables are for the eval-ed function
watch() (
  eval "$(sed -n '/^update_watch() {/,/^}/p' scripts/flux-entrypoint.sh)"
  steamcmd() { printf '"branches"\n"public"\n"buildid" "2"\n'; }
  flux_installed_buildid() { echo 1; }
  players_online() { echo 0; }
  ticks=0
  sleep() { ticks=$((ticks + 1)); [ "${ticks}" -lt 3 ] || exit 0; }
  stale_mods() { printf '%s' "${fake_stale}"; }
  fake_stale="$1"
  rm -f "${uw}/marker"
  SKIP_UPDATE=1 FLUX_LOG="" FLUX_UPDATE_CHECK_SECONDS=1 FLUX_RESTART_MARKER="${uw}/marker" FLUX_STEAM_APP=343050 s="${uw}" PY=(stale_mods)
  update_watch
) >/dev/null 2>&1
watch ""
check "with SKIP_UPDATE a newer build does not restart the server" "1" "$(status test -e "${uw}/marker")"
watch "123"
check "with SKIP_UPDATE a mod update still restarts it" "planned: a mod update (123)" "$(cat "${uw}/marker" 2>/dev/null)"
rm -rf "${uw}"

# --- flux.log: local, rotated, migrated; the start-up banner -------------------------------------
lt="$(mktemp -d)"
rule='====================================================================='
want="$(printf '%s\n %s server image by FluxCloud - https://runonflux.com\n Host this and 30+ other games in one click: https://runonflux.com/games\n%s' "${rule}" "Test Game" "${rule}")"
banner_out="$(FLUX_LOG="${lt}/logs/flux.log" flux_banner "Test Game")"
check "the banner is exactly the FluxCloud text" "${want}" "${banner_out}"
check "the banner is ASCII only" "0" "$(printf '%s' "${banner_out}" | LC_ALL=C grep -c -P '[^\x00-\x7F]')"
check "the banner goes to flux.log too" "${want}" "$(cat "${lt}/logs/flux.log")"
# shellcheck source=scripts/flux-lib.sh
check "flux.log lives in flux-logs on the install volume by default" "/x/flux-logs/flux.log" "$(unset FLUX_LOG FLUX_LOG_DIR; FLUX_SERVER_DIR=/x; source scripts/flux-lib.sh; echo "${FLUX_LOG}")"
check "an empty FLUX_LOG writes no file" "" "$(FLUX_LOG="" flux_log hello >/dev/null; ls "${lt}/none" 2>/dev/null)"
for i in $(seq 1 40); do FLUX_LOG="${lt}/logs/flux.log" FLUX_LOG_MAX_BYTES=500 flux_log "line number ${i} padding padding padding" >/dev/null; done
check "flux.log rotates to one .1" "1" "$([ -s "${lt}/logs/flux.log.1" ] && echo 1 || echo 0)"
check "and the live file stays under the cap" "1" "$([ "$(stat -c %s "${lt}/logs/flux.log")" -le 600 ] && echo 1 || echo 0)"
check "no second rotated copy" "1" "$(status test -e "${lt}/logs/flux.log.2")"
printf 'old 1\nold 2\n' >"${lt}/old.log"
printf 'new 1\n' >"${lt}/mig.log"
FLUX_LOG="${lt}/mig.log" flux_log_migrate "${lt}/old.log" "${lt}/absent.log"
check "an old flux.log is appended to the new one" "new 1 old 1 old 2" "$(tr '\n' ' ' <"${lt}/mig.log" | sed 's/ $//')"
check "and deleted from the data volume" "1" "$(status test -e "${lt}/old.log")"
check "migrating with nothing to migrate is harmless" "0" "$(FLUX_LOG="${lt}/mig.log" status flux_log_migrate "${lt}/old.log")"
rm -rf "${lt}"


# --- a log moves off the volume whole, or not at all ----------------------------------------------
mt="$(mktemp -d)"
echo old >"${mt}/src.old-abc" && echo new >"${mt}/dst"
FLUX_MOVE_SPARE_KB=999999999999 flux_move_log "${mt}/src.old-abc" "${mt}/dst"
check "without room nothing moves, and no partial copy is left" "dst src.old-abc" "$(find "${mt}" -mindepth 1 -printf '%f\n' | sort | tr '\n' ' ' | sed 's/ $//')"
flux_move_log "${mt}/src.old-abc" "${mt}/dst"
check "with room it moves beside the newer one" "new old" "$(cat "${mt}/dst") $(cat "${mt}/dst.old-abc")"
echo keep >"${mt}/a.log"
check "a file is never moved onto itself" "1 keep" "$(status flux_move_log "${mt}/a.log" "${mt}/a.log") $(cat "${mt}/a.log")"
rm -rf "${mt}"

# Only what the move itself set aside is moved: not a name somebody made by hand.
mine="$(mktemp -d)"
mkdir -p "${mine}/v" && echo mine >"${mine}/v/server_log.txt.old-mine.bak"
flux_log_off_sync "${mine}/v/server_log.txt" "${mine}/local/server_log.txt"
check "a file somebody made by hand is not one we set aside" "mine" "$(cat "${mine}/v/server_log.txt.old-mine.bak" 2>/dev/null)"
echo waits >"${mine}/v/b.log"
FLUX_MOVE_SPARE_KB=999999999999 flux_log_off_sync "${mine}/v/b.log" "${mine}/local/b.log"
check "the file we set aside carries our own mark" "1" "$(find "${mine}/v" -name 'b.log.old-flux-??????' | wc -l)"
rm -rf "${mine}"

printf 'lib: %s passed, %s failed\n' "${pass}" "${fail}"

# --- fluxdst.py --------------------------------------------------------------------------------
python3 -m unittest -q tests/test_fluxdst.py 2>&1 | tail -n 5
py=${PIPESTATUS[0]}

[ "${fail}" = "0" ] && [ "${py}" = "0" ]
