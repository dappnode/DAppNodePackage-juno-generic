#!/bin/sh

# Node status report of the Juno package, run as the Docker healthcheck.
# Prints one JSON line (see node_status_tools.sh in dappnode/staker-package-scripts):
# whether Juno is synced, how far along it is and what it is doing, from its own
# JSON-RPC and metrics and from the snapshot marker the entrypoint leaves.
# Juno is not an Ethereum client, so this report carries the verdict (probe kind
# status-report): the dappmanager shows the state given here.
#
# Juno, as of v0.16:
# - starknet_syncing is false when Juno has no head, does not know the highest
#   block yet, or its head is at or past the highest block it knows; an object
#   with current_block_num and highest_block_num otherwise, even one block behind.
# - Juno learns the chain head from the feeder gateway once a minute and raises
#   it to every block it stores, so a gateway it cannot reach leaves it "not
#   syncing" on an old head: the latest block's timestamp must be checked too.
# - The JSON-RPC (the root path serves the newest RPC version) starts only after
#   the database migrations; the metrics server starts before them.
#
# Environment:
#   NODE_STATUS_TOOLS: Path of the shared helpers (default /etc/profile.d/node_status_tools.sh)
#   NODE_STATUS_DIR: Directory of the snapshot marker (default /tmp/node-status)
#   NODE_STATUS_PROC_NET: Socket tables to look for listening ports (default /proc/net/tcp /proc/net/tcp6)
#   HTTP_PORT: JSON-RPC port, also read by the entrypoint (default 6060)
#   ETH_L1_RPC_URL: Ethereum node of the L1 verification, read by the entrypoint; only
#     whether it is set is used here
#   NS_TIMEOUT: See node_status_tools.sh

# At most three calls, each with its own timeout, and none after one fails, so
# the script ends well inside the healthcheck timeout even when Juno hangs
NS_TIMEOUT=${NS_TIMEOUT:-2}

# shellcheck source=/dev/null
. "${NODE_STATUS_TOOLS:-/etc/profile.d/node_status_tools.sh}" || exit 1

NS_RPC_PORT=${HTTP_PORT:-6060}
# Fixed in the entrypoint (--metrics-port)
METRICS_PORT=9090
METRICS_URL="http://127.0.0.1:${METRICS_PORT}/metrics"
SNAPSHOT_MARKER="${NODE_STATUS_DIR:-/tmp/node-status}/snapshot"
PROC_NET_TCP=${NODE_STATUS_PROC_NET:-"/proc/net/tcp /proc/net/tcp6"}

# Oldest the latest block may be for Juno to count as synced. Must match
# probe.maxHeadAgeSeconds in dappnode_package.json.
MAX_HEAD_AGE_SECONDS=300
# Blocks the head may trail the highest block Juno knows and still count as at
# the head: Juno's own default for /ready/sync (--readiness-block-tolerance)
HEAD_TOLERANCE_BLOCKS=6

is_uint() {
    case $1 in
    '' | *[!0-9]*) return 1 ;;
    esac
    return 0
}

# Percentage of $1 over $2, nothing unless both are known and $2 is positive
percent() {
    is_uint "$1" && is_uint "$2" || return 0
    awk -v done="$1" -v total="$2" 'BEGIN { if (total > 0) printf "%.1f\n", done * 100 / total }'
}

# 18647719 -> 18,647,719
commas() {
    awk -v n="$1" 'BEGIN { r = ""; while (length(n) > 3) { r = "," substr(n, length(n) - 2) r; n = substr(n, 1, length(n) - 3) } print n r }'
}

# Succeeds when something listens on TCP port $1 (IPv4 or IPv6, any address)
listening() {
    _port=$(printf ':%04X' "$1")
    set --
    for _table in $PROC_NET_TCP; do
        [ -r "$_table" ] && set -- "$@" "$_table"
    done
    [ $# -gt 0 ] || return 1
    # Columns: sl local_address rem_address st ...; st 0A is LISTEN
    awk -v port="$_port" '$4 == "0A" && substr($2, length($2) - 4) == port { found = 1 } END { exit !found }' "$@"
}

# Bytes of $2 read so far by process $1 or one of its children: tar hands a
# compressed archive to a zstd child, which then holds the file open
read_position() {
    _parent=$1
    _file=$2
    _pids=$_parent
    for _stat in /proc/[0-9]*/stat; do
        _line=""
        { read -r _line <"$_stat"; } 2>/dev/null || continue
        # pid (comm) state ppid ...; comm may hold spaces and parentheses
        # shellcheck disable=SC2086 # split into fields on purpose
        set -- ${_line##*") "}
        [ "${2:-}" = "$_parent" ] || continue
        _pid=${_stat#/proc/}
        _pids="$_pids ${_pid%/stat}"
    done
    _max=""
    for _pid in $_pids; do
        for _fd in "/proc/$_pid/fd/"*; do
            [ "$(readlink "$_fd" 2>/dev/null)" = "$_file" ] || continue
            _pos=$(sed -n 's/^pos:[[:space:]]*//p' "/proc/$_pid/fdinfo/${_fd##*/}" 2>/dev/null)
            is_uint "$_pos" || continue
            if [ -z "$_max" ] || [ "$_pos" -gt "$_max" ]; then
                _max=$_pos
            fi
        done
    done
    [ -n "$_max" ] && printf '%s\n' "$_max"
}

# Prints "<phase>|<progress>" of the snapshot download or extraction the
# entrypoint runs, nothing when there is none. The marker counts only while the
# process it names runs and works on the snapshot file, so a marker left by a
# killed run never makes a starting node look like it downloads.
snapshot_status() {
    [ -f "$SNAPSHOT_MARKER" ] || return 0
    _mpid=""
    _mphase=""
    _mfile=""
    _msize=""
    while IFS='=' read -r _key _value; do
        case $_key in
        pid) _mpid=$_value ;;
        phase) _mphase=$_value ;;
        file) _mfile=$_value ;;
        size) _msize=$_value ;;
        esac
    done <"$SNAPSHOT_MARKER"
    is_uint "$_mpid" && [ -n "$_mphase" ] && [ -n "$_mfile" ] || return 0
    tr '\0' '\n' 2>/dev/null <"/proc/$_mpid/cmdline" | grep -qxF -e "$_mfile" -e "${_mfile##*/}" || return 0
    _progress=""
    case $_mphase in
    "Downloading snapshot")
        _progress=$(percent "$(stat -c %s "$_mfile" 2>/dev/null)" "$_msize")
        ;;
    "Extracting snapshot")
        is_uint "$_msize" || _msize=$(stat -c %s "$_mfile" 2>/dev/null)
        _progress=$(percent "$(read_position "$_mpid" "$_mfile")" "$_msize")
        ;;
    esac
    printf '%s|%s\n' "$_mphase" "$_progress"
}

# The JSON-RPC does not answer: the entrypoint is still preparing the snapshot,
# Juno is migrating its database (metrics already served, RPC not listening
# yet), or Juno is opening it
report_starting() {
    _snapshot=$(snapshot_status)
    if [ -n "$_snapshot" ]; then
        ns_emit starting phase="${_snapshot%%|*}" progress="${_snapshot#*|}"
    elif listening "$METRICS_PORT" && ! listening "$NS_RPC_PORT"; then
        ns_emit starting phase="Migrating database"
    else
        ns_emit starting
    fi
}

if ! syncing=$(ns_rpc starknet_syncing); then
    report_starting
    exit $?
fi

# Latest block, then metrics; none after the first call that fails
height=""
head_time=""
metrics=""
if block=$(ns_rpc starknet_getBlockWithTxHashes '["latest"]'); then
    height=$(ns_json_get "$block" .block_number)
    head_time=$(ns_json_get "$block" .timestamp)
    if ! is_uint "$height" || ! is_uint "$head_time"; then
        height=""
        head_time=""
    fi
    # Only these gauges are needed from the metrics page
    metrics=$(ns_http_get "$METRICS_URL" |
        grep -E '^(sync_best_known_block_number|l1_l2_finalised_height|l1_latest_height)[ {]')
fi

current=""
highest=""
case $syncing in
"{"*)
    current=$(ns_json_get "$syncing" .current_block_num)
    highest=$(ns_json_get "$syncing" .highest_block_num)
    ;;
esac
is_uint "$current" || current=$height
is_uint "$highest" || highest=""

# 0 until Juno learns the chain head from the gateway or stores its first block
best_known=$(printf '%s\n' "$metrics" | ns_metric sync_best_known_block_number) || best_known=""
best_known=${best_known%.*}
is_uint "$best_known" || best_known=""
[ -z "$highest" ] && [ "${best_known:-0}" -gt 0 ] && highest=$best_known

set --

# L1 verification: the L2 block last verified on Ethereum, and whether Juno
# reaches its Ethereum node. The gauges exist only with L1 verification on, and
# l1_latest_height reads 0 when Juno's own call to the Ethereum node fails.
if [ -z "${ETH_L1_RPC_URL:-}" ]; then
    set -- "$@" "detail=Verified on Ethereum:Off (L1 verification disabled)"
else
    verified=$(printf '%s\n' "$metrics" | ns_metric l1_l2_finalised_height) || verified=""
    verified=${verified%.*}
    # The L1 head is ahead of the local chain while Juno syncs; Juno caps it at
    # its own head too (l1_accepted block tag)
    if is_uint "$verified" && is_uint "$height" && [ "$verified" -gt "$height" ]; then
        verified=$height
    fi
    if is_uint "$verified" && [ "$verified" -gt 0 ]; then
        set -- "$@" "detail=Verified on Ethereum:Block $(commas "$verified")"
    fi
    l1_latest=$(printf '%s\n' "$metrics" | ns_metric l1_latest_height) || l1_latest=""
    if [ "$l1_latest" = 0 ]; then
        set -- "$@" "issue=Juno cannot reach its Ethereum node, so verification on Ethereum is paused"
    fi
fi

# No latest block: an empty database, or the call failed
if [ -z "$height" ]; then
    ns_emit syncing target="$highest" "$@"
    exit $?
fi

behind=""
if [ -n "$highest" ]; then
    behind=$((highest - current))
    [ "$behind" -lt 0 ] && behind=0
fi

age=$(($(date +%s) - head_time))

# At the head by Juno's own account: starknet_syncing says so, or trails by a
# few blocks (Juno reports even one block behind), and the metrics do not say
# that the chain head is still unknown
at_head=false
case $syncing in
false)
    [ "$best_known" != 0 ] && at_head=true
    ;;
"{"*)
    [ -n "$behind" ] && [ "$behind" -le "$HEAD_TOLERANCE_BLOCKS" ] && at_head=true
    ;;
esac

if [ "$at_head" = true ] && [ "$age" -le "$MAX_HEAD_AGE_SECONDS" ]; then
    ns_emit synced height="$height" headTime="$head_time" target="$highest" "$@"
    exit $?
fi

if [ "$at_head" = false ] && [ -z "$highest" ]; then
    ns_emit syncing height="$height" headTime="$head_time" phase="Waiting for the chain head" "$@"
elif [ -n "$behind" ] && [ "$behind" -gt "$HEAD_TOLERANCE_BLOCKS" ]; then
    ns_emit syncing height="$height" headTime="$head_time" phase="Downloading blocks" \
        position="$current" target="$highest" "$@"
else
    # At the head by Juno's account, but the head is old: Juno sees no newer
    # block, because the gateway does not answer or it has not polled it yet
    ns_emit syncing height="$height" headTime="$head_time" phase="Catching up" "$@"
fi
exit $?
