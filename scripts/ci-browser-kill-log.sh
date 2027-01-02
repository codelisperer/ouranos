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
#   * for each of those processes that the kernel refused with "load code signature error", what
#     the kernel and the system's code-signing services logged from 3 seconds before to 2 seconds
#     after, whether or not a line names the process. In Apple's published xnu source, error 4 is
#     LOAD_FAILURE, a general failure, and the kernel gives the reason in a separate line. For a
#     program file that had been overwritten, a control on this runner logged "check_signature[pid:
#     N]: error = 1". Two other reasons are logged without a process id, so the search by process id
#     cannot find them (#1353): "unable to create a validated cs_blob object: 85", which a control
#     with a damaged signature logged, and, in the source, "load_code_signature: revalidation
#     failed: N", for a signature the kernel already held and could not check again;
#   * the crash report's path and termination reason for the process, when there is a report;
#   * whether the browser's program file is the one scripts/ci-browser-copy.sh made (inode, size,
#     modification time and SHA-256 against BROWSER_FILE_AT_START), and whether its signature still
#     checks. The status-change time is not compared: it changed in a control where only running
#     the program had happened;
#   * the machine's swap use and memory pressure as the step runs.
# aion/cdp's BROWSER-EXITED message names the process id as "(process N)". With no such message
# in the log, it prints one line about that. It always exits 0: it reports, and the gate step
# has already decided whether the job failed.
#
# Whether or not a browser ended early, it first says whether the installed Chrome changed
# during the job, against CHROME_VERSION_AT_START from scripts/ci-browser-copy.sh, and prints
# the system log's lines from Google's updater since the job started (#1353). Browsers were killed
# with "load code signature error 4", first the installed Chrome and later the copy that
# scripts/ci-browser-copy.sh makes. These lines show whether the updater was at work at the time.
set -u

start_epoch=${JOB_START:-$(( $(date +%s) - 7200 ))}
start=$(date -r "$start_epoch" '+%Y-%m-%d %H:%M:%S')
plist="/Applications/Google Chrome.app/Contents/Info.plist"
now_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null || echo "none")
echo "Installed Google Chrome: ${CHROME_VERSION_AT_START:-unknown} at the start of the job, $now_version now."
echo "--- the system log's lines from Google's updater since $start (the last 40)"
/usr/bin/log show --start "$start" --style compact \
  --predicate 'process CONTAINS[c] "GoogleUpdater" OR process CONTAINS[c] "Keystone" OR process CONTAINS[c] "ksfetch" OR process CONTAINS[c] "ksinstall"' \
  2>&1 | tail -n 40

log_file=${1:-verify.log}
if [ ! -f "$log_file" ] || ! grep -q 'before it was ready' "$log_file"; then
  echo "No browser ended before it was ready in $log_file."
  exit 0
fi

pids=$(grep -oE 'The browser \(process [0-9]+\)' "$log_file" | grep -oE '[0-9]+' | sort -u)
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

  # The kernel's line starts with its time: "2027-01-02 02:28:27.952 Df kernel[0:185c6] proc N: ..."
  refused=$(/usr/bin/log show --start "$start" --style compact \
    --predicate "process == \"kernel\" AND eventMessage CONTAINS \"proc $pid: load code signature error\"" \
    2>/dev/null | grep "proc $pid: load code signature error" | head -n 1 | cut -c1-19)
  if [ -n "$refused" ]; then
    at=$(date -j -f '%Y-%m-%d %H:%M:%S' "$refused" +%s)
    from=$(date -r $(( at - 3 )) '+%Y-%m-%d %H:%M:%S')
    to=$(date -r $(( at + 2 )) '+%Y-%m-%d %H:%M:%S')
    echo "--- the kernel and the code-signing services from $from to $to, around process $pid (the first 200)"
    /usr/bin/log show --start "$from" --end "$to" --info --debug --style compact \
      --predicate '(process == "kernel" AND (eventMessage CONTAINS[c] "sign" OR eventMessage CONTAINS[c] "cs_blob" OR eventMessage CONTAINS "AMFI" OR eventMessage CONTAINS[c] "validat" OR eventMessage CONTAINS "Chrome" OR eventMessage CONTAINS[c] "mac_vnode")) OR process == "amfid" OR process == "syspolicyd"' \
      2>&1 | cut -c1-400 | head -n 200
  fi

  for dir in "$HOME/Library/Logs/DiagnosticReports" /Library/Logs/DiagnosticReports; do
    [ -d "$dir" ] || continue
    grep -rlE "\"pid\" ?: ?$pid," "$dir" 2>/dev/null | while IFS= read -r report; do
      echo "--- the crash report for process $pid: $report"
      grep -E '"(procPath|termination|codeSigning[A-Za-z]*|captureTime|procLaunch)"' "$report" | cut -c1-400
    done
  done
done

browser=${OURANOS_BROWSER:-}
if [ -f "$browser" ]; then
  file_state="$(stat -f 'inode %i, size %z, modified %m' "$browser"), sha256 $(shasum -a 256 < "$browser" | cut -d' ' -f1)"
  echo "--- the browser's program file, $browser"
  echo "when copied: ${BROWSER_FILE_AT_START:-not recorded}"
  echo "now:         $file_state"
  if [ -z "${BROWSER_FILE_AT_START:-}" ]; then
    echo "No earlier state was recorded, so this cannot say whether the file changed."
  elif [ "$file_state" = "$BROWSER_FILE_AT_START" ]; then
    echo "The program file did not change after it was copied."
  else
    echo "The program file CHANGED after it was copied."
  fi
  bundle=${browser%/Contents/MacOS/*}
  if verdict=$(codesign --verify --deep --strict "$bundle" 2>&1); then
    echo "Its bundle's signature still checks (codesign --verify --deep --strict)."
  else
    echo "Its bundle's signature does NOT check now: $verdict"
  fi
fi

echo "--- memory as this step runs"
sysctl vm.swapusage
memory_pressure -Q 2>&1 | tail -n 3
rm -f "$kernel"
exit 0
