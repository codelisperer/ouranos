#!/usr/bin/env bash
# ci-browser-kill-log.sh --- on macOS, print what the system logged about a browser that ended
# before it was ready (#1305)
#
#     scripts/ci-browser-kill-log.sh verify.log
#
# On the macOS runner, a browser that a dokimasia test launched has been killed by signal 9
# before it was ready, with nothing on its standard error, six times between 2026-11-19 and
# 2026-12-03 (the first was reported as exiting with code 0, before #1307). Every time it was
# the browser launched for the suite bt-icon-none, and a rerun of the job passed. The process
# that ran the test does not know who sent the signal; the kernel does, and on macOS it logs
# the processes it kills for memory (memorystatus, also called jetsam) and for an invalid code
# signature.
#
# When the gate's log has a browser that ended before it was ready, this prints:
#   * the kernel's log lines since the job started that are about killing a process;
#   * every log line, from any process, that names the browser's process id as a whole number,
#     whatever words surround it ("[N]", "process N", "p=N" and "pid N" are all forms the
#     kernel and launchd use);
#   * the machine's swap use and memory pressure as the step runs.
# aion/cdp's BROWSER-EXITED message names the process id as "(process N)". With no such message
# in the log, this prints one line and exits 0. It always exits 0: it reports, and the gate step
# has already decided whether the job failed.
set -u

log_file=${1:-verify.log}
if [ ! -f "$log_file" ] || ! grep -q 'before it was ready' "$log_file"; then
  echo "No browser ended before it was ready in $log_file."
  exit 0
fi

pids=$(grep -oE 'The browser \(process [0-9]+\)' "$log_file" | grep -oE '[0-9]+' | sort -u)
start_epoch=${JOB_START:-$(( $(date +%s) - 7200 ))}
start=$(date -r "$start_epoch" '+%Y-%m-%d %H:%M:%S')
echo "A browser ended before it was ready. Process ids named: ${pids:-none}. Log from $start."

kernel=$(mktemp)
/usr/bin/log show --start "$start" --style compact \
  --predicate 'sender == "kernel" AND (eventMessage CONTAINS[c] "kill" OR eventMessage CONTAINS[c] "jetsam" OR eventMessage CONTAINS[c] "CODE SIGNING")' \
  > "$kernel" 2>&1
echo "--- the kernel's lines about killing a process ($(grep -c '' "$kernel") lines; the last 100)"
tail -n 100 "$kernel"

for pid in $pids; do
  echo "--- every log line naming process $pid (the last 40)"
  /usr/bin/log show --start "$start" --style compact \
    --predicate "process != \"log\" AND (processID == $pid OR eventMessage MATCHES \"(?s)(.*[^0-9])?$pid([^0-9].*)?\")" \
    2>&1 | tail -n 40
done

echo "--- memory as this step runs"
sysctl vm.swapusage
memory_pressure -Q 2>&1 | tail -n 3
rm -f "$kernel"
exit 0
