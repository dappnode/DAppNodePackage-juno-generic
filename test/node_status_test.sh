#!/bin/sh
# shellcheck disable=SC1091 # sources files the test writes

# Tests for juno/node-status.sh (the healthcheck status report) and for the snapshot marker
# written by juno/entrypoint.sh.
# Run from anywhere with any POSIX sh: sh test/node_status_test.sh
# Needs jq and the helper library of dappnode/staker-package-scripts, by default checked out next
# to this repository (override with NODE_STATUS_TOOLS=<path to node_status_tools.sh>).
# The network is stubbed by a curl function; the snapshot download and extraction by fake wget
# and tar commands. Needs Linux /proc (the script reads the snapshot progress from it).

cd "$(dirname "$0")/.." || exit 1
NODE_STATUS_TOOLS=${NODE_STATUS_TOOLS:-../staker-package-scripts/scripts/node_status_tools.sh}
if [ ! -f "$NODE_STATUS_TOOLS" ]; then
    echo "Helper library not found: $NODE_STATUS_TOOLS (set NODE_STATUS_TOOLS)" >&2
    exit 1
fi
SCRIPT=$(pwd)/juno/node-status.sh
ENTRYPOINT=$(pwd)/juno/entrypoint.sh
NODE_STATUS_TOOLS=$(cd "$(dirname "$NODE_STATUS_TOOLS")" && pwd)/$(basename "$NODE_STATUS_TOOLS")

PASS=0
FAIL=0
# Physical path: the script compares it with the targets of /proc/<pid>/fd links
TMP=$(cd "$(mktemp -d)" && pwd -P) || exit 1
NODE_STATUS_DIR="$TMP/status"
WORK="$TMP/work"
FAKE_DIR="$TMP/fake"
mkdir -p "$NODE_STATUS_DIR" "$WORK" "$FAKE_DIR" "$TMP/bin" "$TMP/data"
HELPER_PIDS=""
# shellcheck disable=SC2329 # called by the EXIT trap
cleanup() {
    : >"$FAKE_DIR/wget.go"
    : >"$FAKE_DIR/tar.go"
    for pid in $HELPER_PIDS; do kill "$pid" 2>/dev/null; done
    rm -rf "$TMP"
}
trap cleanup EXIT

# check <name> <expected> <actual>
check() {
    if [ "$2" = "$3" ]; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"
    fi
}

# Stubbed node. STUB_RPC: up (default) or down (connection refused). STUB_SYNCING and STUB_BLOCK:
# JSON results of starknet_syncing and starknet_getBlockWithTxHashes; STUB_BLOCK=error makes the
# latter answer with a JSON-RPC error (Juno without blocks). STUB_METRICS: body of the metrics
# endpoint, which refuses connections when unset. Each call is logged to $TMP/calls as
# "<url>[ <method> <params>] max-time=<seconds>".
# shellcheck disable=SC2329 # called by the library under test
curl() {
    _url=""
    _data=""
    _max_time=""
    while [ $# -gt 0 ]; do
        case $1 in
        --data) _data=$2 && shift ;;
        --max-time) _max_time=$2 && shift ;;
        http://*) _url=$1 ;;
        esac
        shift
    done
    _method=""
    _params=""
    if [ -n "$_data" ]; then
        _method=$(printf '%s' "$_data" | jq -r .method)
        _params=$(printf '%s' "$_data" | jq -c .params)
    fi
    echo "$_url${_method:+ $_method $_params} max-time=$_max_time" >>"$TMP/calls"
    case $_url in
    */metrics)
        [ -n "${STUB_METRICS+set}" ] || return 7
        printf '%s' "$STUB_METRICS"
        return 0
        ;;
    esac
    [ "${STUB_RPC:-up}" = up ] || return 7
    case $_method in
    starknet_syncing) _result=$STUB_SYNCING ;;
    starknet_getBlockWithTxHashes)
        if [ "$STUB_BLOCK" = error ]; then
            printf '{"jsonrpc":"2.0","id":1,"error":{"code":24,"message":"Block not found"}}'
            return 0
        fi
        _result=$STUB_BLOCK
        ;;
    *) _result=null ;;
    esac
    printf '{"jsonrpc":"2.0","id":1,"result":%s}' "$_result"
}

# Runs the healthcheck script with the stubbed curl: sets OUT (stdout), RC, LINES and CALLS
run_status() {
    : >"$TMP/calls"
    # shellcheck disable=SC1090
    OUT=$(. "$SCRIPT" 2>"$TMP/stderr")
    RC=$?
    LINES=$(printf '%s\n' "$OUT" | grep -c .)
    CALLS=$(cat "$TMP/calls")
}

# Fails unless OUT is one JSON object that follows the status report contract
validate() {
    _errors=$(printf '%s\n' "$OUT" | jq -r '
        def int: type == "number" and . == floor and . >= 0;
        def short($n): type == "string" and length > 0 and length <= $n;
        [
            (if .version != 1 then "version" else empty end),
            (if (.state | IN("starting", "syncing", "synced", "error")) | not then "state" else empty end),
            (keys - ["version", "state", "phase", "progress", "height", "headTime", "position", "target",
                "unit", "peers", "awaitingTarget", "background", "issues", "details"] | .[] | "unknown key \(.)"),
            (if has("phase") and (.phase | short(60) | not) then "phase" else empty end),
            (if has("progress") and ((.progress | type) != "number" or .progress < 0 or .progress > 100
                or (.state != "synced" and .progress > 99.9)) then "progress" else empty end),
            (["height", "headTime", "position", "target", "peers"][] as $k
                | if has($k) and (.[$k] | int | not) then $k else empty end),
            (if has("awaitingTarget") and .awaitingTarget != true then "awaitingTarget" else empty end),
            (if has("background") and (.background | short(60) | not) then "background" else empty end),
            (if has("issues") and ((.issues | type) != "array" or (.issues | length) > 5
                or any(.issues[]; short(120) | not)) then "issues" else empty end),
            (if has("details") and ((.details | type) != "array" or (.details | length) > 8
                or any(.details[]; (.label | short(40) | not) or (.value | short(120) | not))) then "details" else empty end),
            (if has("progress") and (has("position") or has("target")) then "progress with position" else empty end),
            (if (tojson | utf8bytelength) > 2048 then "size" else empty end)
        ] | join(", ")' 2>/dev/null) || _errors="not JSON"
    check "$1: one line" 1 "$LINES"
    check "$1: follows the contract" "" "$_errors"
    check "$1: exit code" 0 "$RC"
    check "$1: nothing on stderr" "" "$(cat "$TMP/stderr")"
}

# field <jq filter>: value from OUT, compact
field() {
    printf '%s\n' "$OUT" | jq -c "$1" 2>/dev/null
}

# block <number> <timestamp>: starknet_getBlockWithTxHashes result as Juno builds it
block() {
    printf '{"status":"ACCEPTED_ON_L2","block_hash":"0xab","parent_hash":"0xaa","block_number":%s,"new_root":"0x1","timestamp":%s,"sequencer_address":"0x2","starknet_version":"0.14.1","transactions":["0x3","0x4"]}' "$1" "$2"
}

# syncing <starting> <current> <highest>: starknet_syncing object
syncing() {
    printf '{"starting_block_hash":"0x1","starting_block_num":%s,"current_block_hash":"0x2","current_block_num":%s,"highest_block_hash":"0x3","highest_block_num":%s}' "$1" "$2" "$3"
}

# metrics <best known> <L2 block verified on L1> <latest L1 block>: Prometheus page, numbers as
# the Go client writes them; an empty argument leaves the gauge out
metrics() {
    printf '# HELP sync_blockchain_height Current blockchain height (latest block number)\n# TYPE sync_blockchain_height gauge\nsync_blockchain_height 1.8647719e+07\n'
    [ -n "$1" ] && printf '# TYPE sync_best_known_block_number gauge\nsync_best_known_block_number %s\n' "$1"
    [ -n "$2" ] && printf 'l1_finalised_height 2.3891e+07\nl1_l2_finalised_height %s\n' "$2"
    [ -n "$3" ] && printf 'l1_latest_height %s\n' "$3"
    printf 'rpc_server_requests{method="starknet_syncing"} 12\n'
}

# Socket tables: listen <port>... writes $TMP/tcp with those ports in LISTEN state, plus an
# established connection from port 6060 that must not count
listen() {
    {
        echo "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode"
        echo "   0: 0100007F:17AC 0100007F:A1B2 01 00000000:00000000 00:00000000 00000000     0        0 1 1 0000000000000000 20 4 30 10 -1"
        for _p in "$@"; do
            printf '   1: 00000000:%04X 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 2 1 0000000000000000 100 0 0 10 0\n' "$_p"
        done
    } >"$TMP/tcp"
}
export NODE_STATUS_PROC_NET="$TMP/tcp $TMP/tcp6-absent"

# write_marker <pid> <phase> <file> <size>: marker as the entrypoint writes it
write_marker() {
    printf 'pid=%s\nphase=%s\nfile=%s\nsize=%s\n' "$1" "$2" "$3" "$4" >"$NODE_STATUS_DIR/snapshot"
}

# wait_for <file>: waits up to 10 s for a file to exist
wait_for() {
    _tries=0
    while [ ! -e "$1" ] && [ "$_tries" -lt 100 ]; do
        sleep 0.1
        _tries=$((_tries + 1))
    done
    [ -e "$1" ]
}

# Fake wget: prints its "Length:" line, writes 250 bytes, waits for $FAKE_DIR/wget.go, writes the
# rest and exits with $FAKE_WGET_STATUS. Arguments as the entrypoint passes them.
cat >"$TMP/bin/wget" <<'EOF'
#!/bin/sh
out=""
while [ $# -gt 0 ]; do
    case $1 in -O) out=$2 && shift ;; esac
    shift
done
echo "--2026-11-30 10:00:00--  http://snapshots.invalid/latest" >&2
echo "Length: 1000 (1000) [application/zstd]" >&2
head -c 250 /dev/zero >"$out"
: >"$FAKE_DIR/wget.ready"
while [ ! -e "$FAKE_DIR/wget.go" ]; do sleep 0.1; done
head -c 750 /dev/zero >>"$out"
echo "done" >&2
exit "${FAKE_WGET_STATUS:-0}"
EOF
# Fake tar: reads 400 bytes of the archive (in a child that holds the file, like the zstd child of
# GNU tar, when $FAKE_TAR_CHILD is set), waits for $FAKE_DIR/tar.go and exits with $FAKE_TAR_STATUS
cat >"$TMP/bin/tar" <<'EOF'
#!/bin/sh
archive=""
while [ $# -gt 0 ]; do
    case $1 in -xf) archive=$2 && shift ;; esac
    shift
done
hold='exec 3<"$1"; dd bs=400 count=1 <&3 >/dev/null 2>&1; : >"$FAKE_DIR/tar.ready"; while [ ! -e "$FAKE_DIR/tar.go" ]; do sleep 0.1; done; :'
if [ -n "${FAKE_TAR_CHILD:-}" ]; then
    sh -c "$hold" zstd "$archive" &
    wait
else
    exec 3<"$archive"
    dd bs=400 count=1 <&3 >/dev/null 2>&1
    : >"$FAKE_DIR/tar.ready"
    while [ ! -e "$FAKE_DIR/tar.go" ]; do sleep 0.1; done
fi
exit "${FAKE_TAR_STATUS:-0}"
EOF
chmod +x "$TMP/bin/wget" "$TMP/bin/tar"
export FAKE_DIR

# Starts a process like a running wget of the snapshot (its command line names the file) and sets
# FAKE_PID
start_fake_process() {
    sh -c 'sleep 60; :' wget -O "$1" >/dev/null 2>&1 &
    FAKE_PID=$!
    HELPER_PIDS="$HELPER_PIDS $FAKE_PID"
}

NOW=$(date +%s)
H=18647719
STUB_BLOCK=$(block "$H" "$((NOW - 10))")
STUB_SYNCING=false
# shellcheck disable=SC2034 # read by the script under test
ETH_L1_RPC_URL=ws://execution.mainnet.dncore.dappnode:8546
SNAPSHOT="$WORK/mainnet.tar"
head -c 1000 /dev/zero >"$SNAPSHOT"

echo "starting"
STUB_RPC=down
listen
run_status
validate "node down"
check "node down: report" '{"version":1,"state":"starting"}' "$OUT"
check "node down: only starknet_syncing called, root path" "http://127.0.0.1:6060 starknet_syncing [] max-time=2" "$CALLS"

listen 9090
run_status
validate "migrating"
check "migrating: metrics served, RPC not listening" '{"version":1,"state":"starting","phase":"Migrating database"}' "$OUT"
check "migrating: no further call" "1" "$(printf '%s\n' "$CALLS" | grep -c .)"

listen 9090 6060
run_status
check "RPC listening but not answering: plain starting" '{"version":1,"state":"starting"}' "$OUT"

listen 6060
run_status
check "metrics not listening: plain starting" '{"version":1,"state":"starting"}' "$OUT"

# shellcheck disable=SC2034 # read by the script under test
HTTP_PORT=7070
listen 9090 6060
run_status
check "HTTP_PORT: RPC called on that port" "http://127.0.0.1:7070 starknet_syncing [] max-time=2" "$CALLS"
check "HTTP_PORT: that port not listening means migrating" '"Migrating database"' "$(field .phase)"
unset HTTP_PORT

echo "snapshot marker"
listen
start_fake_process "$SNAPSHOT"
head -c 250 /dev/zero >"$SNAPSHOT"
write_marker "$FAKE_PID" "Downloading snapshot" "$SNAPSHOT" 1000
run_status
validate "snapshot download"
check "snapshot download: report" '{"version":1,"state":"starting","phase":"Downloading snapshot","progress":25}' "$OUT"

write_marker "$FAKE_PID" "Downloading snapshot" "$SNAPSHOT" ""
run_status
check "snapshot download without size: no progress" '{"version":1,"state":"starting","phase":"Downloading snapshot"}' "$OUT"

head -c 1000 /dev/zero >"$SNAPSHOT"
write_marker "$FAKE_PID" "Downloading snapshot" "$SNAPSHOT" 1000
run_status
check "snapshot download: progress never 100 while running" "99.9" "$(field .progress)"

rm -f "$SNAPSHOT"
run_status
check "snapshot download before the file exists: no progress" '{"version":1,"state":"starting","phase":"Downloading snapshot"}' "$OUT"
head -c 1000 /dev/zero >"$SNAPSHOT"

write_marker "$FAKE_PID" "Downloading snapshot" "$WORK/other.tar" 1000
run_status
check "marker naming a process that does not work on the file is ignored" '{"version":1,"state":"starting"}' "$OUT"

sh -c 'exit 0' &
DEAD_PID=$!
wait "$DEAD_PID"
write_marker "$DEAD_PID" "Downloading snapshot" "$SNAPSHOT" 1000
run_status
validate "stale marker"
check "marker of a finished download is ignored" '{"version":1,"state":"starting"}' "$OUT"
listen 9090
run_status
check "stale marker while Juno migrates: migration reported" '"Migrating database"' "$(field .phase)"
listen

write_marker "" "Downloading snapshot" "$SNAPSHOT" 1000
run_status
check "marker without pid is ignored" '{"version":1,"state":"starting"}' "$OUT"

write_marker "$FAKE_PID" "" "$SNAPSHOT" 1000
run_status
check "marker without phase is ignored" '{"version":1,"state":"starting"}' "$OUT"

printf 'garbage\n' >"$NODE_STATUS_DIR/snapshot"
run_status
validate "garbage marker"
check "garbage marker: plain starting" '{"version":1,"state":"starting"}' "$OUT"

for mode in "" child; do
    rm -f "$FAKE_DIR/tar.ready" "$FAKE_DIR/tar.go"
    FAKE_TAR_CHILD=$mode "$TMP/bin/tar" --checkpoint=65536 -xf "$SNAPSHOT" -C "$TMP/data" &
    TAR_PID=$!
    HELPER_PIDS="$HELPER_PIDS $TAR_PID"
    wait_for "$FAKE_DIR/tar.ready"
    write_marker "$TAR_PID" "Extracting snapshot" "$SNAPSHOT" ""
    run_status
    validate "extraction ${mode:-by tar}"
    check "extraction ${mode:-by tar}: read position of the archive" \
        '{"version":1,"state":"starting","phase":"Extracting snapshot","progress":40}' "$OUT"
    : >"$FAKE_DIR/tar.go"
    wait "$TAR_PID"
done
run_status
check "extraction finished: marker ignored" '{"version":1,"state":"starting"}' "$OUT"

echo "synced"
STUB_RPC=up
STUB_SYNCING=false
STUB_METRICS=$(metrics 1.8647719e+07 1.8640001e+07 2.3891234e+07)
write_marker "$FAKE_PID" "Downloading snapshot" "$SNAPSHOT" 1000
run_status
validate "synced"
check "synced: report" "{\"version\":1,\"state\":\"synced\",\"height\":$H,\"headTime\":$((NOW - 10)),\"target\":$H,\"details\":[{\"label\":\"Verified on Ethereum\",\"value\":\"Block 18,640,001\"}]}" "$OUT"
check "synced: calls" "$(printf '%s\n%s\n%s' \
    "http://127.0.0.1:6060 starknet_syncing [] max-time=2" \
    "http://127.0.0.1:6060 starknet_getBlockWithTxHashes [\"latest\"] max-time=2" \
    "http://127.0.0.1:9090/metrics max-time=2")" "$CALLS"
check "synced: a marker is ignored once the RPC answers" "null" "$(field .phase)"
rm -f "$NODE_STATUS_DIR/snapshot"

STUB_SYNCING=$(syncing 18600000 "$H" $((H + 6)))
STUB_METRICS=$(metrics $((H + 6)) "" "")
run_status
validate "synced within tolerance"
check "synced within tolerance: Juno reports 6 blocks behind" "\"synced\" $((H + 6))" "$(field .state) $(field .target)"

STUB_SYNCING=false
STUB_BLOCK=$(block "$H" "$((NOW - 290))")
run_status
check "synced: latest block 290 s old" '"synced"' "$(field .state)"

unset STUB_METRICS
STUB_BLOCK=$(block "$H" "$((NOW - 10))")
run_status
validate "synced without metrics"
check "synced without metrics: report" "{\"version\":1,\"state\":\"synced\",\"height\":$H,\"headTime\":$((NOW - 10))}" "$OUT"

echo "freshness"
STUB_METRICS=$(metrics $H 1.8640001e+07 2.3891234e+07)
STUB_BLOCK=$(block "$H" "$((NOW - 310))")
run_status
validate "stale head"
check "stale head: not synced although Juno says it is not syncing" '"syncing" "Catching up"' "$(field .state) $(field .phase)"
check "stale head: head reported, no position or target" "$H $((NOW - 310)) null null" \
    "$(field .height) $(field .headTime) $(field .position) $(field .target)"

STUB_SYNCING=$(syncing 18600000 "$H" $((H + 2)))
run_status
check "stale head within tolerance: catching up" '"syncing" "Catching up"' "$(field .state) $(field .phase)"

echo "syncing"
STUB_SYNCING=$(syncing 0 120000 $H)
STUB_BLOCK=$(block 120000 1640000000)
STUB_METRICS=$(metrics $H 1.10000e+05 2.3891234e+07)
run_status
validate "downloading blocks"
check "downloading blocks: report" "{\"version\":1,\"state\":\"syncing\",\"phase\":\"Downloading blocks\",\"height\":120000,\"headTime\":1640000000,\"position\":120000,\"target\":$H,\"details\":[{\"label\":\"Verified on Ethereum\",\"value\":\"Block 110,000\"}]}" "$OUT"

STUB_METRICS=$(metrics $H 1.8640001e+07 2.3891234e+07)
run_status
check "downloading blocks: L1-verified block capped at the head" '[{"label":"Verified on Ethereum","value":"Block 120,000"}]' "$(field .details)"

STUB_SYNCING=$(syncing 18600000 "$H" $((H + 7)))
STUB_BLOCK=$(block "$H" "$((NOW - 10))")
run_status
validate "7 blocks behind"
check "7 blocks behind a recent head: downloading blocks" "\"syncing\" \"Downloading blocks\" $H $((H + 7))" \
    "$(field .state) $(field .phase) $(field .position) $(field .target)"

STUB_SYNCING=false
STUB_METRICS=$(metrics 0 "" 2.3891234e+07)
run_status
validate "chain head unknown"
check "chain head unknown: waiting" '"syncing" "Waiting for the chain head" null' "$(field .state) $(field .phase) $(field .target)"

STUB_METRICS=$(metrics "" "" "")
run_status
check "best known gauge absent: Juno's not syncing is trusted" '"synced"' "$(field .state)"

STUB_BLOCK=error
STUB_SYNCING=false
STUB_METRICS=$(metrics 0 "" "")
run_status
validate "no blocks"
check "no blocks: syncing without head" '{"version":1,"state":"syncing"}' "$OUT"
check "no blocks: no metrics call after the failed call" "2" "$(printf '%s\n' "$CALLS" | grep -c .)"

STUB_BLOCK=null
STUB_SYNCING=$(syncing 0 5 $H)
run_status
validate "latest block missing"
check "latest block missing: target from starknet_syncing" "{\"version\":1,\"state\":\"syncing\",\"target\":$H}" "$OUT"

STUB_BLOCK='{"block_number":"x","timestamp":1}'
STUB_SYNCING=false
run_status
validate "malformed block"
check "malformed block: no head" '{"version":1,"state":"syncing"}' "$OUT"

STUB_SYNCING='"unexpected"'
STUB_BLOCK=$(block "$H" "$((NOW - 10))")
STUB_METRICS=$(metrics $H "" "")
run_status
validate "unexpected starknet_syncing"
check "unexpected starknet_syncing: not at the head" "\"syncing\" \"Catching up\"" "$(field .state) $(field .phase)"

echo "L1 verification"
STUB_SYNCING=false
STUB_METRICS=$(metrics $H 1.8640001e+07 0)
run_status
validate "L1 unreachable"
check "L1 unreachable: issue" '["Juno cannot reach its Ethereum node, so verification on Ethereum is paused"]' "$(field .issues)"
check "L1 unreachable: still synced" '"synced"' "$(field .state)"

STUB_METRICS=$(metrics $H 0 2.3891234e+07)
run_status
check "nothing verified on L1 yet: no detail, no issue" "null null" "$(field .details) $(field .issues)"

ETH_L1_RPC_URL=""
STUB_METRICS=$(metrics $H "" "")
run_status
validate "L1 verification disabled"
check "L1 verification disabled: detail" '[{"label":"Verified on Ethereum","value":"Off (L1 verification disabled)"}]' "$(field .details)"
check "L1 verification disabled: no issue" "null" "$(field .issues)"
# shellcheck disable=SC2034 # read by the script under test
ETH_L1_RPC_URL=ws://execution.mainnet.dncore.dappnode:8546

echo "entrypoint snapshot marker"
# The marker functions of the entrypoint, without running it
sed -n '/^write_snapshot_marker() {/,/^}/p; /^follow_snapshot_download() {/,/^}/p; /^download_snapshot() {/,/^}/p; /^extract_snapshot() {/,/^}/p' \
    "$ENTRYPOINT" >"$TMP/entrypoint_functions.sh"
check "entrypoint: four marker functions found" "4" "$(grep -c '^[a-z_]*() {$' "$TMP/entrypoint_functions.sh")"
cat >"$TMP/entrypoint_env.sh" <<EOF
NODE_STATUS_DIR="$NODE_STATUS_DIR"
SNAPSHOT_MARKER="$NODE_STATUS_DIR/snapshot"
JUNO_DIR="$TMP/data"
SNAPSHOT_URL=http://snapshots.invalid/latest
snapshot=mainnet.tar
PATH="$TMP/bin:\$PATH"
. "$TMP/entrypoint_functions.sh"
EOF

printf '%s\n' "Length: 109283994788 (102G) [application/zstd]" "Saving to: 'mainnet.tar'" |
    (cd "$WORK" && . "$TMP/entrypoint_env.sh" && follow_snapshot_download 4242 2>"$TMP/follow.err")
check "follow: marker with the size from wget's Length line" \
    "pid=4242 phase=Downloading snapshot file=$WORK/mainnet.tar size=109283994788" \
    "$(tr '\n' ' ' <"$NODE_STATUS_DIR/snapshot" | sed 's/ $//')"
check "follow: output passed through to stderr" "$(printf '%s\n%s' "Length: 109283994788 (102G) [application/zstd]" "Saving to: 'mainnet.tar'")" "$(cat "$TMP/follow.err")"
rm -f "$NODE_STATUS_DIR/snapshot"
printf 'Length: unspecified [application/zstd]\n' |
    (cd "$WORK" && . "$TMP/entrypoint_env.sh" && follow_snapshot_download 4242 2>/dev/null)
check "follow: no size, no marker" "" "$(ls "$NODE_STATUS_DIR")"
(cd / && . "$TMP/entrypoint_env.sh" && write_snapshot_marker 1 "Downloading snapshot" "")
check "marker: file path in the root directory" "file=/mainnet.tar" "$(grep '^file=' "$NODE_STATUS_DIR/snapshot")"
rm -f "$NODE_STATUS_DIR/snapshot"

# The download as the entrypoint runs it, with the healthcheck asked midway
rm -f "$SNAPSHOT" "$FAKE_DIR/wget.ready" "$FAKE_DIR/wget.go"
(cd "$WORK" && . "$TMP/entrypoint_env.sh" && download_snapshot 2>"$TMP/download.err"
    echo $? >"$TMP/download.status") &
DOWNLOAD_PID=$!
HELPER_PIDS="$HELPER_PIDS $DOWNLOAD_PID"
wait_for "$FAKE_DIR/wget.ready"
_tries=0
while ! grep -q '^size=1000$' "$NODE_STATUS_DIR/snapshot" 2>/dev/null && [ "$_tries" -lt 100 ]; do
    sleep 0.1
    _tries=$((_tries + 1))
done
STUB_RPC=down
listen
run_status
validate "download in the entrypoint"
check "download in the entrypoint: phase and progress" \
    '{"version":1,"state":"starting","phase":"Downloading snapshot","progress":25}' "$OUT"
: >"$FAKE_DIR/wget.go"
wait "$DOWNLOAD_PID"
check "download: exit status of wget" "0" "$(cat "$TMP/download.status")"
check "download: snapshot written" "1000" "$(wc -c <"$SNAPSHOT" | tr -d ' ')"
check "download: wget output passed through to stderr" "$(printf '%s\n%s\n%s' \
    "--2026-11-30 10:00:00--  http://snapshots.invalid/latest" "Length: 1000 (1000) [application/zstd]" "done")" \
    "$(cat "$TMP/download.err")"
check "download: marker and fifo removed at the end" "" "$(ls "$NODE_STATUS_DIR")"

# A failing wget stops the entrypoint (set -e) with its exit status, as before
: >"$FAKE_DIR/wget.go"
OUT=$(cd "$WORK" && FAKE_WGET_STATUS=8 sh -ec ". '$TMP/entrypoint_env.sh'; download_snapshot 2>/dev/null; echo continued")
check "download failure: entrypoint exits with wget's status" "8 " "$? $OUT"
check "download failure: marker and fifo removed" "" "$(ls "$NODE_STATUS_DIR")"

# Without a fifo (unwritable status directory) wget runs as before
OUT=$(cd "$WORK" && sh -ec ". '$TMP/entrypoint_env.sh'; NODE_STATUS_DIR=/dev/null/status; download_snapshot 2>/dev/null; echo continued")
check "download without fifo: still downloads" "0 continued 1000" "$? $OUT $(wc -c <"$SNAPSHOT" | tr -d ' ')"

# The extraction as the entrypoint runs it
rm -f "$FAKE_DIR/tar.ready" "$FAKE_DIR/tar.go"
(cd "$WORK" && . "$TMP/entrypoint_env.sh" && FAKE_TAR_CHILD=1 extract_snapshot
    echo $? >"$TMP/extract.status") &
EXTRACT_PID=$!
HELPER_PIDS="$HELPER_PIDS $EXTRACT_PID"
wait_for "$FAKE_DIR/tar.ready"
wait_for "$NODE_STATUS_DIR/snapshot"
run_status
validate "extraction in the entrypoint"
check "extraction in the entrypoint: phase and progress" \
    '{"version":1,"state":"starting","phase":"Extracting snapshot","progress":40}' "$OUT"
: >"$FAKE_DIR/tar.go"
wait "$EXTRACT_PID"
check "extraction: exit status of tar" "0" "$(cat "$TMP/extract.status")"
check "extraction: marker removed at the end" "" "$(ls "$NODE_STATUS_DIR")"

OUT=$(cd "$WORK" && FAKE_TAR_STATUS=2 sh -ec ". '$TMP/entrypoint_env.sh'; extract_snapshot; echo continued")
check "extraction failure: entrypoint exits with tar's status" "2 " "$? $OUT"
check "extraction failure: marker removed" "" "$(ls "$NODE_STATUS_DIR")"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
