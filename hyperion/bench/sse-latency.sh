#!/usr/bin/env bash
# sse-latency.sh --- /ping latency on :uv while SSE streams are open (#1238, item 3).
#
#   hyperion/bench/sse-latency.sh WORKERS "K1 K2 ..." [OUT-DIR]
#
# WORKERS is a number, or "default" to leave HYPERION_WORKERS unset, so that the server runs
# with the backend's shipped worker count.
#
# For each K, starts hyperion/bench/server.lisp on :uv with HYPERION_WORKERS=WORKERS, opens K
# streams on /sse with curl, checks that each one is receiving events, then runs wrk on /ping:
# 5 seconds of warm-up, then 10 seconds measured with --latency. It prints one line per K with
# the worker count read from the server's own "listening" line, the open streams counted from
# their output, and wrk's p50, p90, p99, requests per second, non-2xx responses and socket
# errors. The raw outputs stay in OUT-DIR.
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
echo "# root=$root commit=$(git -C "$root" rev-parse --short HEAD) workers=$workers wrk -t$threads -c$conns host=$(uname -s) cpus=$(nproc) out=$out"

for k in $counts; do
  log="$out/server-w$workers-k$k.log"
  if [ "$workers" = default ]; then
    HYPERION_SERVER=uv CL_SOURCE_REGISTRY="$root//:" \
      sbcl --dynamic-space-size 4096 --script "$root/hyperion/bench/server.lisp" $port > "$log" 2>&1 &
  else
    HYPERION_SERVER=uv HYPERION_WORKERS=$workers CL_SOURCE_REGISTRY="$root//:" \
      sbcl --dynamic-space-size 4096 --script "$root/hyperion/bench/server.lisp" $port > "$log" 2>&1 &
  fi
  server=$!
  for _ in $(seq 1 600); do grep -q 'listening' "$log" && break; sleep 0.5; done
  if ! grep -q 'listening' "$log"; then echo "k=$k: the server did not start; see $log"; kill $server; exit 1; fi
  listened=$(grep -o 'workers [^,]*' "$log" | head -1)
  pids=()
  for i in $(seq 1 "$k"); do
    curl -sN "http://127.0.0.1:$port/sse" > "$out/stream-w$workers-k$k-$i.txt" 2>/dev/null &
    pids+=($!)
  done
  sleep 3
  open=0
  for i in $(seq 1 "$k"); do
    [ -s "$out/stream-w$workers-k$k-$i.txt" ] && open=$((open + 1))
  done
  wrk -t"$threads" -c"$conns" -d5s "http://127.0.0.1:$port/ping" > /dev/null 2>&1
  wrk -t"$threads" -c"$conns" -d10s --latency "http://127.0.0.1:$port/ping" > "$out/wrk-w$workers-k$k.txt" 2>&1
  w="$out/wrk-w$workers-k$k.txt"
  p50=$(awk '/^ +50%/{print $2}' "$w"); p90=$(awk '/^ +90%/{print $2}' "$w"); p99=$(awk '/^ +99%/{print $2}' "$w")
  rps=$(awk '/^Requests\/sec/{print $2}' "$w")
  non2xx=$(awk '/Non-2xx/{print $NF}' "$w"); errors=$(grep -o 'Socket errors:.*' "$w")
  echo "k=$k ($listened, streams receiving events: $open) p50=$p50 p90=$p90 p99=$p99 rps=$rps non-2xx=${non2xx:-0} ${errors:-socket errors: none}"
  # Only when streams were opened: a bare `wait` would wait for the server too.
  if [ "$k" -gt 0 ]; then
    for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done
    wait "${pids[@]}" 2>/dev/null
  fi
  curl -s "http://127.0.0.1:$port/quit" > /dev/null
  wait $server
done
