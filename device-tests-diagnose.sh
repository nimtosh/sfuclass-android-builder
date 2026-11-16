#!/usr/bin/env bash
# =============================================================================
# device-tests-diagnose.sh — why the Maestro flows of the last device-tests run failed
# (Classroom Platform v12.1 · V12-22). Run in the builder Codespace after device-tests.sh.
#
# Reads the report the runner sent back (/workspaces/device-tests-logs/<time>/result/) and writes
# device-tests-diagnose.txt next to this script: per failed flow the step Maestro stopped at and
# its message, the end of Maestro's output, the screenshots taken, and the end of the install and
# emulator logs. The runner already removed the test password and email from these logs; lines that
# look like keys or tokens are left out here as well.
#
# Usage:  bash device-tests-diagnose.sh            the last run
#         bash device-tests-diagnose.sh <time>     a particular one (a folder name in device-tests-logs)
# =============================================================================
set -uo pipefail
export LC_ALL=C
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUTFILE="$HERE/device-tests-diagnose.txt"
BASE=/workspaces/device-tests-logs
RUN="${1:-$(ls -1 "$BASE" 2>/dev/null | sort | tail -n 1)}"
RESULT="$BASE/$RUN/result"
[ -n "$RUN" ] && [ -d "$RESULT" ] || { echo "No result of a device-tests run found in $BASE." >&2; exit 1; }
SECRETS='AKIA[0-9A-Z]{16}|sk_(live|test)_[0-9A-Za-z]+|PRIVATE KEY|xox[abprs]-[0-9A-Za-z-]+|ghp_[0-9A-Za-z]{20,}|github_pat_|gho_[0-9A-Za-z]{20,}|E2E_PASSWORD=|DEVICE_TESTS_KEY|VITE_KT_'
clean() { grep -Ev "$SECRETS" | cut -c1-300; }

{
  echo "device-tests diagnosis — run $RUN"
  echo
  echo "== Report"
  clean < "$RESULT/report.txt"
  for log in "$RESULT"/flows-*.log; do
    [ -f "$log" ] || continue
    cell="$(basename "$log" .log)"; cell="${cell#flows-}"
    echo
    echo "================================================================"
    echo "== Cell $cell: run.sh output (first 40 and last 60 lines)"
    head -n 40 "$log" | clean
    echo "  ..."
    tail -n 60 "$log" | clean
    # Per flow: the failed step from Maestro's command record, and the end of its log.
    for dir in "$RESULT/$cell"/*/; do
      [ -d "$dir" ] || continue
      flow="$(basename "$dir")"
      echo
      echo "-- $cell / $flow"
      node - "$dir" <<'JS' | clean
const fs = require('fs');
const path = require('path');
const walk = (d) => fs.readdirSync(d, { withFileTypes: true }).flatMap((e) =>
  e.isDirectory() ? walk(path.join(d, e.name)) : [path.join(d, e.name)]);
const files = walk(process.argv[2]).filter((f) => /^commands.*\.json$/.test(path.basename(f))).sort();
let found = false;
for (const file of files) {
  let data;
  try { data = JSON.parse(fs.readFileSync(file, 'utf8')); } catch (e) { console.log(`  ${path.basename(file)}: unreadable (${e.message})`); continue; }
  const items = Array.isArray(data) ? data : (data && data.commands) || [];
  let done = 0;
  for (const item of items) {
    const meta = (item && item.metadata) || {};
    if (meta.status === 'COMPLETED') done += 1;
    if (meta.status === 'FAILED' || meta.status === 'WARNED') {
      found = true;
      const cmd = (item && item.command) || {};
      const key = Object.keys(cmd)[0] || '?';
      console.log(`  ${meta.status} at step ${done + 1}: ${key} ${JSON.stringify(cmd[key] || {}).slice(0, 240)}`);
      const msg = meta.error && (meta.error.message || meta.error);
      if (msg) console.log(`  message: ${String(msg).slice(0, 400)}`);
    }
  }
  console.log(`  (${path.basename(file)}: ${done} steps completed)`);
}
if (!found) console.log('  no failed step recorded in the command files');
JS
      # What the screen showed when the flow failed (e2e/run.sh saves it on Android).
      [ -f "$dir/after-failure.txt" ] && clean < "$dir/after-failure.txt" | sed 's/^/  /'
      f="$(find "$dir" -type f -name 'maestro.log' 2>/dev/null | head -n 1)"
      if [ -n "$f" ]; then
        echo "  end of maestro.log (errors and warnings):"
        grep -E 'ERROR|WARN|Exception|failed|Failed' "$f" | tail -n 20 | clean | sed 's/^/    /'
      fi
      shots="$(find "$dir" -type f -name '*.png' 2>/dev/null)"
      echo "  screenshots: $(printf '%s' "$shots" | grep -c . ) $(printf '%s\n' "$shots" | sed "s#^$RESULT/##" | head -n 2 | tr '\n' ' ')"
    done
  done
  if [ -f "$RESULT/probe-ui.txt" ]; then
    echo
    echo "================================================================"
    echo "== Sign-in probe: what the screen shows 45 seconds after Enter"
    clean < "$RESULT/probe-ui.txt"
    [ -f "$RESULT/probe-screen.png" ] && echo "  (screenshot: probe-screen.png — in the main Codespace's android-apk/device-tests-$RUN/)"
    echo
    echo "== App crashes (Android's crash buffer; the probe, then the whole run)"
    for f in probe-crash.txt crash.txt; do
      if [ -s "$RESULT/$f" ]; then echo "-- $f"; grep -vE '^-+ beginning of' "$RESULT/$f" | head -n 60 | clean; fi
    done
    [ -s "$RESULT/probe-crash.txt" ] || [ -s "$RESULT/crash.txt" ] || echo "  none recorded"
    echo
    echo "== Sign-in probe: the app's log lines (last 80)"
    tail -n 80 "$RESULT/probe-logcat.txt" 2>/dev/null | clean
    echo
    echo "== Sign-in probe: Maestro's output"
    tail -n 30 "$RESULT/probe-run.log" 2>/dev/null | clean
  fi
  for f in install.log instrumented.log emulator.log avd.log sdkmanager.log; do
    [ -f "$RESULT/$f" ] || continue
    echo
    echo "== $f (last 15 lines)"
    tail -n 15 "$RESULT/$f" | clean
  done
  echo
  echo "== Files that came back"
  (cd "$RESULT" && find . -type f | sort | head -n 80)
} > "$OUTFILE" 2>&1

echo "Written: $OUTFILE ($(wc -l < "$OUTFILE") lines)."
echo "Show it with:  cat device-tests-diagnose.txt"
