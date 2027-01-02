#!/usr/bin/env bash
# sse-latency.sh --- /ping latency on :uv while SSE streams are open (#1238, item 3).
#
#   hyperion/bench/sse-latency.sh WORKERS "K1 K2 ..." [OUT-DIR]
#
# WORKERS is a number, or "default" to run the server with HYPERION_WORKERS removed from its
# environment, so that it uses the backend's shipped worker count.
#
# For each K, starts hyperion/bench/server.lisp on :uv with that worker count, opens K streams
# on /sse with curl, and checks that each one is open and receiving events. Then it runs wrk on
# /ping: 5 seconds of warm-up, then 10 seconds measured with --latency. It prints one line per K
# with the worker count read from the server's own "listening" line, the number of streams
# that were open, and wrk's p50, p90, p99, requests per second, non-2xx responses and socket
# errors. The raw outputs stay in OUT-DIR.
#
# The script stops with exit status 1, and stops what it started, when the server does not
# start, fewer than K streams are open, wrk fails, or wrk's output lacks a figure.
#
# Needs wrk and curl, a built vendor/libuv, and a free port 8099. Run it with nothing else
# compiling or testing on the machine, because the latencies are read against a quiet host.
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
workers=$1
counts=$2
out=${3:-$(mktemp -d)}
port=8099
threads=${WRK_THREADS:-4}
conns=${WRK_CONNECTIONS:-32}
mkdir -p "$out"

server=""
pids=()

stop_streams() {
  if [ ${#pids[@]} -gt 0 ]; then
    kill "${pids[@]}" 2>/dev/null
    wait "${pids[@]}" 2>/dev/null
  fi
  pids=()
}

# Ask the server to quit, and check that it answered 200: with every worker held by a stream it
# can answer 503 until a stream's handler notices its client left, which happens at its next
# write. Retry for up to 10 seconds, then terminate it.
stop_server() {
  [ -n "$server" ] || return 0
  local deadline=$((SECONDS + 10))
  while kill -0 "$server" 2>/dev/null && [ $SECONDS -lt $deadline ]; do
    code=$(curl -s -m 2 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/quit")
    [ "$code" = 200 ] && break
    sleep 0.5
  done
  while kill -0 "$server" 2>/dev/null && [ $SECONDS -lt $deadline ]; do sleep 0.2; done
  if kill -0 "$server" 2>/dev/null; then
    echo "the server did not stop after /quit; terminating it" >&2
    kill "$server" 2>/dev/null
  fi
  wait "$server" 2>/dev/null
  server=""
}

cleanup() { stop_streams; stop_server; }
trap cleanup EXIT
trap 'exit 130' INT TERM

fail() { echo "$1" >&2; exit 1; }

echo "# root=$root commit=$(git -C "$root" rev-parse --short HEAD) workers=$workers wrk -t$threads -c$conns host=$(uname -s) cpus=$(nproc) out=$out"

for k in $counts; do
  log="$out/server-w$workers-k$k.log"
  if [ "$workers" = default ]; then
    env -u HYPERION_WORKERS HYPERION_SERVER=uv CL_SOURCE_REGISTRY="$root//:" \
      sbcl --dynamic-space-size 4096 --script "$root/hyperion/bench/server.lisp" $port > "$log" 2>&1 &
  else
    HYPERION_SERVER=uv HYPERION_WORKERS=$workers CL_SOURCE_REGISTRY="$root//:" \
      sbcl --dynamic-space-size 4096 --script "$root/hyperion/bench/server.lisp" $port > "$log" 2>&1 &
  fi
  server=$!
  for _ in $(seq 1 600); do grep -q 'listening' "$log" && break; sleep 0.5; done
  grep -q 'listening' "$log" || fail "k=$k: the server did not start; see $log"
  listened=$(grep -o 'workers [^,]*' "$log" | head -1)

  for i in $(seq 1 "$k"); do
    curl -sN "http://127.0.0.1:$port/sse" > "$out/stream-w$workers-k$k-$i.txt" 2>/dev/null &
    pids+=($!)
  done
  sleep 3
  # A stream is open when its curl is still running and it has received an SSE event. A
  # refused stream gets a 503 body and its curl exits, so neither condition holds for it.
  open=0
  for i in $(seq 1 "$k"); do
    if kill -0 "${pids[$((i - 1))]}" 2>/dev/null \
        && grep -q '^data: ' "$out/stream-w$workers-k$k-$i.txt"; then
      open=$((open + 1))
    fi
  done
  [ "$open" -eq "$k" ] || fail "k=$k: only $open of $k streams are open; see $out/stream-w$workers-k$k-*.txt"

  w="$out/wrk-w$workers-k$k.txt"
  wrk -t"$threads" -c"$conns" -d5s "http://127.0.0.1:$port/ping" > /dev/null 2>&1 \
    || fail "k=$k: the warm-up wrk run failed"
  wrk -t"$threads" -c"$conns" -d10s --latency "http://127.0.0.1:$port/ping" > "$w" 2>&1 \
    || fail "k=$k: wrk failed; see $w"
  p50=$(awk '/^ +50%/{print $2}' "$w"); p90=$(awk '/^ +90%/{print $2}' "$w"); p99=$(awk '/^ +99%/{print $2}' "$w")
  rps=$(awk '/^Requests\/sec/{print $2}' "$w")
  [ -n "$p50" ] && [ -n "$p90" ] && [ -n "$p99" ] && [ -n "$rps" ] \
    || fail "k=$k: wrk's output lacks a percentile or the rate; see $w"
  non2xx=$(awk '/Non-2xx/{print $NF}' "$w"); errors=$(grep -o 'Socket errors:.*' "$w")
  echo "k=$k ($listened, streams open: $open) p50=$p50 p90=$p90 p99=$p99 rps=$rps non-2xx=${non2xx:-0} ${errors:-socket errors: none}"

  stop_streams
  stop_server
done
