#!/bin/bash
# Shared helpers for the Don't Starve Together image.
#
# SOURCING THIS FILE MUST STAY SIDE-EFFECT FREE: tests/test-flux.sh sources it directly and
# calls the functions with made-up inputs. Everything that decides something takes its inputs
# as arguments, so the decision can be tested without a server, Steam or Docker.

# ---------------------------------------------------------------------------------------------
# Paths. Two volumes: the install (SteamCMD's, disposable, local to the node: about 4.3 GB, and
# the Workshop mods under ugc_mods/) and the data, which is the server's persistent storage root:
# the cluster (settings, both worlds, the player lists) and our own files in flux/.
# ---------------------------------------------------------------------------------------------
FLUX_SERVER_DIR="${FLUX_SERVER_DIR:-/mnt/dst/server}"
FLUX_DATA_DIR="${FLUX_DATA_DIR:-/mnt/dst/data}"
# The cluster's folder under the data volume. FIXED, never the server's name: the previous image
# named the folder after CLUSTER_NAME, so renaming the server started a new, empty world.
FLUX_CLUSTER="${FLUX_CLUSTER:-Cluster_1}"
FLUX_DIR="${FLUX_DIR:-${FLUX_DATA_DIR}/flux}"
# flux.log is on a LOCAL volume, never a synced one: it is written on every line, and on a synced
# volume that would be constant Syncthing traffic. One rotated copy (flux.log.1).
FLUX_LOG_DIR="${FLUX_LOG_DIR:-${FLUX_SERVER_DIR}/flux-logs}"
FLUX_LOG="${FLUX_LOG-${FLUX_LOG_DIR}/flux.log}"
FLUX_LOG_MAX_BYTES="${FLUX_LOG_MAX_BYTES:-5242880}"
# The game's own logs (server_log.txt, server_chat_log.txt, per shard): local too, see flux_log_off_sync.
FLUX_GAME_LOG_DIR="${FLUX_GAME_LOG_DIR:-${FLUX_LOG_DIR}/game}"
# What the hub reads: the state of the server (starting, updating, running, token problems).
FLUX_STATE_FILE="${FLUX_STATE_FILE:-${FLUX_DIR}/state.json}"
FLUX_BACKUP_DIR="${FLUX_BACKUP_DIR:-${FLUX_DIR}/backups}"
FLUX_GAME_BIN="${FLUX_GAME_BIN:-dontstarve_dedicated_server_nullrenderer_x64}"
FLUX_STEAM_APP="${FLUX_STEAM_APP:-343050}"
# Steam's app for the GAME (the Workshop's app id), not the dedicated server's.
FLUX_WORKSHOP_APP="${FLUX_WORKSHOP_APP:-322330}"
# Each shard's console is its stdin: a FIFO the supervisor holds open and the server reads.
FLUX_CONSOLE_DIR="${FLUX_CONSOLE_DIR:-/tmp}"
FLUX_CONSOLE_LOCK="${FLUX_CONSOLE_LOCK:-/tmp/flux-console.lock}"
FLUX_RESTART_MARKER="${FLUX_RESTART_MARKER:-/tmp/flux-restart-requested}"

# One line, to the container's output and (when FLUX_LOG is set) to flux.log, rotated at
# FLUX_LOG_MAX_BYTES (the old file becomes flux.log.1).
flux_log_raw() {
  printf '%s\n' "$1"
  if [ -n "${FLUX_LOG}" ] && mkdir -p "$(dirname "${FLUX_LOG}")" 2>/dev/null; then
    printf '%s\n' "$1" >>"${FLUX_LOG}" 2>/dev/null || return 0
    flux_rotate_log "${FLUX_LOG}" "${FLUX_LOG_MAX_BYTES}"
  fi
  return 0
}

flux_log() {
  flux_log_raw "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [flux] $*"
}

# Moves $1 to $1.1 (replacing the previous one) once it is larger than $2 bytes.
flux_rotate_log() {
  local size
  size="$(stat -c %s "$1" 2>/dev/null || echo 0)"
  if [ "${size}" -gt "$2" ] 2>/dev/null; then
    mv -f "$1" "$1.1" 2>/dev/null
  fi
  return 0
}

# One of the game's own log files, $1 in the cluster, becomes a link to $2, outside the volume: the
# volume is synced to the standby, and Syncthing rewrote the whole file there every time the game
# appended to it. A file already there (a restore can bring one back) is set aside on the same
# volume, which needs no room, the link is made, and then it is moved (flux_move_log); what cannot
# move waits for a later start. Called before every launch.
flux_log_off_sync() {
  local link="$1" target="$2" old rc=0
  mkdir -p "$(dirname "${link}")" "$(dirname "${target}")" || return 1
  if [ -f "${link}" ] && [ ! -L "${link}" ]; then
    [ ! "${link}" -ef "${target}" ] || return 1
    mv -f "${link}" "$(mktemp -u "${link}.old-flux-XXXXXX")" || return 1
  fi
  [ "$(readlink "${link}")" = "${target}" ] || ln -sfn "${target}" "${link}" || return 1
  # What was set aside moves over now, or on a later start when there is room.
  for old in "${link}".old-flux-??????; do
    [ -f "${old}" ] && [ ! -L "${old}" ] || continue
    flux_move_log "${old}" "${target}" || rc=1
  done
  return "${rc}"
}

# The start-up banner, through the normal log path (docker logs, the panel's log). ASCII only.
# $1 = the game's name.
flux_banner() {
  local rule='====================================================================='
  flux_log_raw "${rule}"
  flux_log_raw " $1 server image by FluxCloud - https://runonflux.com"
  flux_log_raw " Host this and 30+ other games in one click: https://runonflux.com/games"
  flux_log_raw "${rule}"
}

# Once per start: a flux.log an older image left on the synced data volume ($@) is appended to
# the new one and deleted there, so Syncthing stops carrying it.
flux_log_migrate() {
  local old
  [ -n "${FLUX_LOG}" ] || return 0
  for old in "$@"; do
    [ -f "${old}" ] && [ "${old}" != "${FLUX_LOG}" ] || continue
    mkdir -p "$(dirname "${FLUX_LOG}")" 2>/dev/null
    if [ -s "${old}" ]; then
      cat "${old}" >>"${FLUX_LOG}" 2>/dev/null || continue
    fi
    rm -f "${old}" "${old}.tmp"
  done
  return 0
}

flux_truthy() {
  case "${1,,}" in
    1 | true | yes | on) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------------------------------------
# Inputs.
# ---------------------------------------------------------------------------------------------

# $1 = a port as given. Prints it, or returns 1 for a value that is not a usable port.
flux_valid_port() {
  local value="$1"
  [[ "${value}" =~ ^[0-9]{1,5}$ ]] || return 1
  value=$((10#${value}))
  [ "${value}" -ge 1024 ] && [ "${value}" -le 65535 ] || return 1
  printf '%s' "${value}"
}

# $1 = DST_CAVES as given. Caves are ON unless it says otherwise: they are half of the game.
flux_caves_enabled() {
  [ -z "$1" ] && return 0
  flux_truthy "$1"
}

# $1 = the cluster token. A Klei token is one line with no spaces ("pds-g^KU_xxxx^1^...").
# Returns 1 for anything that cannot be one, so a pasted sentence or two tokens never reach the
# file the server reads.
flux_valid_token() {
  local t="$1"
  [ "${#t}" -ge 20 ] && [ "${#t}" -le 512 ] || return 1
  [[ "${t}" =~ ^[!-~]+$ ]]
}

# $1 = a token. Prints a short fingerprint, so a refusal can be remembered without the token.
flux_token_fingerprint() {
  printf '%s' "$1" | sha256sum | cut -c1-16
}

# $1 = a line of a shard's log. Prints the Klei account error when the server says it will not
# start (measured with no token and with a made-up one: `[200] Account Failed (6):
# "E_INVALID_TOKEN"`, then "!!!! Your Server Will Not Start !!!!" and the process HANGS, it does
# not exit). Returns 1 for any other line.
flux_token_error() {
  [[ "$1" =~ Account\ Failed\ \([0-9]+\):\ \"(E_[A-Z_]+)\" ]] || return 1
  printf '%s' "${BASH_REMATCH[1]}"
}

# $1 = an E_ code from flux_token_error. True when it is the TOKEN that is wrong (the owner has to
# make a new one), false for a code that may only mean Klei's servers had a bad moment.
flux_token_refused() {
  case "$1" in
    E_INVALID_TOKEN | E_EXPIRED_TOKEN | E_TOKEN* | E_BANNED*) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------------------------------------
# The restart budget: a server that keeps dying is not fixed by restarting it here forever.
# ---------------------------------------------------------------------------------------------

# $1 = now (epoch seconds), $2 = window in seconds, $3.. = the times of earlier restarts.
# Prints the restarts that are still inside the window, space separated.
flux_restarts_in_window() {
  local now="$1" window="$2" t kept=()
  shift 2
  for t in "$@"; do
    [ "${t}" -gt $((now - window)) ] && kept+=("${t}")
  done
  printf '%s' "${kept[*]}"
}

# $1 = why the last generation ended. Planned and requested ones (an update, the owner's restart)
# are the plan working, not a crash.
flux_restart_counts() {
  case "$1" in
    planned* | requested*) return 1 ;;
    *) return 0 ;;
  esac
}

# $1 = FLUX_RESTART_TIME ("HH:MM", 24 hour). Prints the minute of the day, or fails for empty
# (no scheduled restart) and for anything that is not a time of day.
flux_restart_minute_of_day() {
  local value="$1" h m
  [[ "${value}" =~ ^([0-9]{1,2}):([0-9]{2})$ ]] || return 1
  h=$((10#${BASH_REMATCH[1]}))
  m=$((10#${BASH_REMATCH[2]}))
  [ "${h}" -le 23 ] && [ "${m}" -le 59 ] || return 1
  printf '%s' $((h * 60 + m))
}

# $1 = minute of the day the restart is set for, $2 = the current minute of the day,
# $3 = the current second of that minute. Prints how many seconds until the next restart. A
# restart due this very minute is tomorrow's: a cluster that restarts at 05:00 and is back up at
# 05:00:40 must not restart again.
flux_seconds_until() {
  local target="$1" now_min="$2" now_sec="${3:-0}" delta
  delta=$(((target - now_min) * 60 - now_sec))
  [ "${delta}" -le 0 ] && delta=$((delta + 86400))
  printf '%s' "${delta}"
}

# $1 = the warning the owner asked for, in minutes. Prints it clamped to 0..30 (5 when unusable).
flux_warn_minutes() {
  local value="${1:-5}"
  [[ "${value}" =~ ^[0-9]+$ ]] || value=5
  value=$((10#${value}))
  [ "${value}" -gt 30 ] && value=30
  printf '%s' "${value}"
}

# $1 = number to keep, then the files NEWEST FIRST. Prints the ones to delete.
flux_files_to_prune() {
  local keep="$1" i=0 f
  shift
  for f in "$@"; do
    i=$((i + 1))
    [ "${i}" -gt "${keep}" ] && printf '%s\n' "${f}"
  done
  return 0
}

# $1 = directory, $2 = glob, for files named <UTC time>-..., as the backups are. Prints them newest
# first BY NAME. One named more than 5 minutes ahead of this clock (made on a node whose clock ran
# fast) is left out: it must not count as the newest, or take a kept place from one made here.
flux_dated_files() {
  local f name ahead
  ahead="$(date -u -d "@$(($(date +%s) + 300))" +%Y%m%d-%H%M%S)"
  # shellcheck disable=SC2086  # $2 is a glob on purpose; names are ours, no spaces
  for f in "$1"/$2; do
    name="${f##*/}"
    [ -e "${f}" ] && [[ ! "${name:0:15}" > "${ahead}" ]] && printf '%s\n' "${f}"
  done | LC_ALL=C sort -r
}

# $1 = directory, $2 = glob, $3 = number to keep. Ranked by the newer of the time in the name and
# the file time (an old archive copied in today is not the first to go), leaving out whichever is
# more than 5 minutes ahead of this clock; with both ahead the file stays and takes no keep slot.
# A name without a time (somebody's own copy) goes by the name alone, as in flux_dated_files.
flux_prune() {
  local f name stamp mtime ahead files=()
  ahead="$(date -u -d "@$(($(date +%s) + 300))" +%Y%m%d-%H%M%S)"
  # shellcheck disable=SC2086  # $2 is a glob on purpose; names are ours, no spaces
  mapfile -t files < <(for f in "$1"/$2; do
    [ -e "${f}" ] || continue
    name="${f##*/}"
    # A name without our stamp was made by hand: never counted, never deleted.
    [[ "${name}" =~ ^[0-9]{8}-[0-9]{6} ]] || continue
    stamp="${name:0:15}"
    mtime=""
    [[ "${name}" =~ ^[0-9]{8}-[0-9]{6} ]] && mtime="$(date -u -r "${f}" +%Y%m%d-%H%M%S)"
    [[ "${stamp}" > "${ahead}" ]] && stamp=""
    [[ "${mtime}" > "${ahead}" || ! "${mtime}" > "${stamp}" ]] || stamp="${mtime}"
    [ -z "${stamp}" ] || printf '%s %s\n' "${stamp}" "${f}"
  done | LC_ALL=C sort -r | cut -d' ' -f2-)
  while IFS= read -r f; do
    [ -n "${f}" ] && rm -f "${f}"
  done < <(flux_files_to_prune "$3" "${files[@]}")
}

# ---------------------------------------------------------------------------------------------
# Updates.
# ---------------------------------------------------------------------------------------------

# Reads `steamcmd +app_info_print` output on stdin; prints the public branch's build id.
flux_public_buildid() {
  awk '
    /"branches"/ { inb = 1 }
    inb && /"public"/ { inp = 1 }
    inp && /"buildid"/ { gsub(/"/, "", $2); print $2; exit }
  '
}

# $1 = the install's appmanifest. Prints the installed build id.
flux_installed_buildid() {
  [ -f "$1" ] || return 0
  awk '/"buildid"/ { gsub(/"/, "", $2); print $2; exit }' "$1"
}

# ---------------------------------------------------------------------------------------------
# The running server.
# ---------------------------------------------------------------------------------------------

flux_cluster_dir() {
  printf '%s' "${FLUX_DATA_DIR}/${FLUX_CLUSTER}"
}

# $1 = Master or Caves. The shard's own log, which the server rewrites on every start and where
# the answers to console commands land (at once: measured).
flux_shard_log() {
  printf '%s' "$(flux_cluster_dir)/$1/server_log.txt"
}

flux_console_fifo() {
  printf '%s' "${FLUX_CONSOLE_DIR}/flux-console-${1,,}"
}

# $1 = Master or Caves. The pid of that shard's server, or nothing. Anchored on the binary: a
# pattern like "-shard Master" alone also matches any shell whose command line mentions it.
flux_shard_pid() {
  pgrep -f "^\./${FLUX_GAME_BIN} .*-shard $1( |\$)" 2>/dev/null | head -1
}

# $1 = a console command as given. One line with no control characters: the console takes one
# line of Lua per command.
flux_console_line() {
  local cmd="${1//[$'\r\n']/ }"
  printf '%s' "${cmd}" | LC_ALL=C tr -d '\000-\037\177'
}

# $1 = Master or Caves, $2 = one line of Lua. Written into the shard's stdin; returns 1 when that
# shard is not running, without blocking.
flux_console() {
  local fifo cmd
  fifo="$(flux_console_fifo "$1")"
  [ -p "${fifo}" ] || return 1
  [ -n "$(flux_shard_pid "$1")" ] || return 1
  cmd="$(flux_console_line "$2")"
  # shellcheck disable=SC2016  # expanded by the inner bash, from its own arguments
  timeout 2 bash -c 'printf "%s\n" "$1" >"$2"' _ "${cmd}" "${fifo}"
}

# Moves the set-aside log $1 to $2, or beside it (same .old-flux-XXXXXX ending) when $2 exists: never
# appended, so old lines do not land after new ones. Copied under a temporary name, and only with
# room for it (and FLUX_MOVE_SPARE_KB to spare); the original goes only after a complete copy.
flux_move_log() {
  local src="$1" dst="$2" part need avail
  [ ! "${src}" -ef "${dst}" ] || return 1
  # Copied and then not removable would be copied again on every start.
  [ -w "$(dirname "${src}")" ] || return 1
  [ ! -e "${dst}" ] || dst="${dst}.${src##*.}"
  part="${dst}.part"
  mkdir -p "$(dirname "${dst}")" || return 1
  need=$((($(stat -c %s "${src}") + 1023) / 1024))
  avail="$(df -Pk "$(dirname "${dst}")" | awk 'NR == 2 {print $4}')"
  [ "${avail:-0}" -gt $((need + ${FLUX_MOVE_SPARE_KB:-65536})) ] || return 1
  if cp -p "${src}" "${part}" && mv -f "${part}" "${dst}"; then
    rm -f "${src}"
  else
    rm -f "${part}"
    return 1
  fi
}
