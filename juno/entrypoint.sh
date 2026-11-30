#!/bin/sh

set -e

JUNO_DIR=/var/lib/juno

echo "Starting Juno node with the following parameters:"
echo "Juno data directory: $JUNO_DIR"
echo "Snapshot URL: $SNAPSHOT_URL"
echo "Network: $NETWORK"
echo "Ethereum L1 RPC URL: $ETH_L1_RPC_URL"
echo "WebSocket enabled: $ENABLE_WS"
echo "WebSocket port: $WS_PORT"
echo "WebSocket host: $WS_HOST"
echo "Extra options: $EXTRA_OPTS"

# echo all envs
printenv

# Read by the healthcheck (node-status) to report the snapshot download and extraction before Juno
# serves its RPC. Writing it never changes what the snapshot steps do or how they fail.
NODE_STATUS_DIR=/tmp/node-status
SNAPSHOT_MARKER="${NODE_STATUS_DIR}/snapshot"

# A marker left by a container that was killed mid-download must not outlive that run
rm -f "${SNAPSHOT_MARKER}" "${SNAPSHOT_MARKER}.tmp"

# Writes the snapshot marker atomically
# Arguments: PID of wget or tar, phase, size of the snapshot in bytes (may be empty)
write_snapshot_marker() {
  {
    mkdir -p "${NODE_STATUS_DIR}" &&
      printf 'pid=%s\nphase=%s\nfile=%s\nsize=%s\n' "$1" "$2" "${PWD%/}/${snapshot}" "$3" >"${SNAPSHOT_MARKER}.tmp" &&
      mv -f "${SNAPSHOT_MARKER}.tmp" "${SNAPSHOT_MARKER}"
  } 2>/dev/null
}

# Copies the output of wget (stdin) to stderr, where wget writes it, and records the snapshot size
# from its "Length: <bytes> (...)" line
# Arguments: PID of wget
follow_snapshot_download() {
  while IFS= read -r line || [ -n "$line" ]; do
    printf '%s\n' "$line" >&2
    case $line in
    "Length: "[0-9]*)
      size=${line#Length: }
      write_snapshot_marker "$1" "Downloading snapshot" "${size%% *}" || true
      ;;
    esac
  done
}

# Downloads the snapshot with wget in the background, so its PID can vouch for the marker.
# Returns the exit status of wget.
download_snapshot() {
  fifo="${NODE_STATUS_DIR}/wget.fifo"
  if ! { mkdir -p "${NODE_STATUS_DIR}" && rm -f "$fifo" && mkfifo "$fifo"; } 2>/dev/null; then
    # shellcheck disable=SC2086 # unquoted as before
    wget --progress=dot:giga -O $snapshot $SNAPSHOT_URL
    return
  fi
  # shellcheck disable=SC2086 # unquoted as before
  wget --progress=dot:giga -O $snapshot $SNAPSHOT_URL 2>"$fifo" &
  wget_pid=$!
  write_snapshot_marker "$wget_pid" "Downloading snapshot" "" || true
  follow_snapshot_download "$wget_pid" <"$fifo"
  wget_status=0
  wait "$wget_pid" || wget_status=$?
  rm -f "$fifo" "${SNAPSHOT_MARKER}"
  return "$wget_status"
}

# Extracts the snapshot with tar in the background, so its PID can vouch for the marker.
# Returns the exit status of tar.
extract_snapshot() {
  tar --checkpoint=65536 -xf $snapshot -C $JUNO_DIR &
  tar_pid=$!
  write_snapshot_marker "$tar_pid" "Extracting snapshot" "" || true
  tar_status=0
  wait "$tar_pid" || tar_status=$?
  rm -f "${SNAPSHOT_MARKER}"
  return "$tar_status"
}

# if dir is empty and URL is configured, download the snapshot
if [ "$(ls -A $JUNO_DIR)" ]; then
  echo "Skipping snapshot download."
elif [ -n "$SNAPSHOT_URL" ]; then
  echo "Juno data directory is empty. Downloading snapshot."
  snapshot=mainnet.tar
  download_snapshot
  extract_snapshot
  rm $snapshot
fi

ethnode=""
if [ -n "$ETH_L1_RPC_URL" ]; then
  echo "Using Ethereum node to verify the state on L1."
  ethnode="--eth-node $ETH_L1_RPC_URL"
else
  echo "L1 verification is disabled."
  ethnode="--disable-l1-verification"
fi

wsopts=""
if [ "$ENABLE_WS" = "true" ]; then
  echo "WebSocket interface enabled."
  wsopts="--ws --ws-port ${WS_PORT:-6061} --ws-host ${WS_HOST:-0.0.0.0}"
fi

juno \
  --network $NETWORK \
  --http \
  --http-port ${HTTP_PORT:-6060} \
  --http-host 0.0.0.0 \
  --db-path $JUNO_DIR \
  --metrics \
  --metrics-port 9090 \
  --metrics-host 0.0.0.0 \
  $ethnode $wsopts $EXTRA_OPTS

