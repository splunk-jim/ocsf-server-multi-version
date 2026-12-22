#!/usr/bin/env bash
#
# Measure how much Erlang VM memory the running OCSF server uses while handling requests.
#
# The server must be started as a *named* Erlang node so this script can attach to it:
#
#   SCHEMA_FILE=~/ocsf-compiled-schemas/<file>.json elixir --sname ocsf -S mix phx.server
#   (or: ... iex --sname ocsf -S mix phx.server)
#
# Then, from another terminal:
#
#   scripts/mem-probe.sh [--url URL] [--requests N] [--concurrency C] [--node NAME]
#
# Options:
#   --url URL          URL to request            (default: http://localhost:8080/classes)
#   --requests N       total requests to send    (default: 20)
#   --concurrency C    parallel curl processes   (default: 1)
#   --node NAME        server node short name    (default: ocsf)
#
# Reports memory before the load, the peak during it, and the value 3 seconds after.
# Uses :erlang.memory(), which is the VM's view, not the OS resident size.

set -euo pipefail

URL="http://localhost:8080/classes"
REQUESTS=20
CONCURRENCY=1
NODE_NAME="ocsf"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --url)         URL="$2"; shift ;;
    --requests)    REQUESTS="$2"; shift ;;
    --concurrency) CONCURRENCY="$2"; shift ;;
    --node)        NODE_NAME="$2"; shift ;;
    -h|--help)     sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done

command -v elixir >/dev/null || die "elixir not found on PATH"
command -v curl   >/dev/null || die "curl not found on PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET="${NODE_NAME}@$(hostname -s)"
WORK="$(mktemp -d)"
SAMPLES="$WORK/samples.txt"
STOP="$WORK/stop"
SAMPLER_PID=""

cleanup() {
  [ -n "$SAMPLER_PID" ] && kill "$SAMPLER_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

# The server must answer, and be reachable as an Erlang node.
curl -s -o /dev/null --max-time 30 "$URL" || die "cannot reach $URL - is the server running?"

echo "Attaching to $TARGET ..."
elixir --sname "check_$$" -e "System.halt(if Node.connect(:\"$TARGET\"), do: 0, else: 3)" \
  || die "cannot connect to node $TARGET. Start the server with: elixir --sname $NODE_NAME -S mix phx.server"

elixir --sname "probe_$$" "$SCRIPT_DIR/mem_sampler.exs" "$TARGET" "$SAMPLES" "$STOP" &
SAMPLER_PID=$!

# Wait for the first sample so "before" is a true baseline.
for _ in $(seq 1 100); do
  [ -s "$SAMPLES" ] && break
  sleep 0.1
done
[ -s "$SAMPLES" ] || die "sampler produced no data"
sleep 1

echo "Sending $REQUESTS request(s) to $URL with concurrency $CONCURRENCY ..."
LOAD_START=$(awk 'END {print $1}' "$SAMPLES")
seq "$REQUESTS" | xargs -P "$CONCURRENCY" -I{} \
  curl -s -o /dev/null -w "%{http_code} %{time_total}\n" "$URL" > "$WORK/responses.txt"
LOAD_END=$(awk 'END {print $1}' "$SAMPLES")

sleep 3 # let the VM settle / garbage collect
touch "$STOP"
wait "$SAMPLER_PID" 2>/dev/null || true
SAMPLER_PID=""

mb() { awk -v b="$1" 'BEGIN { printf "%.1f", b / 1048576 }'; }

# columns: 1=ms 2=total 3=processes 4=binary 5=ets 6=code
BEFORE_TOTAL=$(awk -v t="$LOAD_START" '$1 <= t { v = $2 } END { print v }' "$SAMPLES")
BEFORE_PROC=$(awk -v t="$LOAD_START" '$1 <= t { v = $3 } END { print v }' "$SAMPLES")
PEAK_TOTAL=$(awk 'NR == 1 || $2 > m { m = $2 } END { print m }' "$SAMPLES")
PEAK_PROC=$(awk 'NR == 1 || $3 > m { m = $3 } END { print m }' "$SAMPLES")
AFTER_TOTAL=$(awk 'END { print $2 }' "$SAMPLES")
AFTER_PROC=$(awk 'END { print $3 }' "$SAMPLES")

echo
printf '%-18s %10s %12s\n' "" "total (MB)" "processes (MB)"
printf '%-18s %10s %12s\n' "before load"        "$(mb "$BEFORE_TOTAL")" "$(mb "$BEFORE_PROC")"
printf '%-18s %10s %12s\n' "peak"               "$(mb "$PEAK_TOTAL")"   "$(mb "$PEAK_PROC")"
printf '%-18s %10s %12s\n' "3s after load"      "$(mb "$AFTER_TOTAL")"  "$(mb "$AFTER_PROC")"
printf '%-18s %10s\n'      "peak above before"  "$(mb $((PEAK_TOTAL - BEFORE_TOTAL)))"
echo
echo "Responses:"
awk '{ c[$1]++; s += $2; if ($2 > m) m = $2; n++ }
     END { for (k in c) printf "  HTTP %s: %d\n", k, c[k];
           printf "  avg %.2fs, max %.2fs\n", s / n, m }' "$WORK/responses.txt"
