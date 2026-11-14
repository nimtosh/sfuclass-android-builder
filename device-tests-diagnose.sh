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
      python3 - "$dir" <<'PY' | clean
import json, os, sys
d = sys.argv[1]
found = False
paths = sorted(os.path.join(root, f) for root, _, files in os.walk(d) for f in files if f.startswith('commands') and f.endswith('.json'))
for path in paths:
    name = os.path.basename(path)
    try:
        data = json.load(open(path))
    except Exception as e:
        print(f'  {name}: unreadable ({e})'); continue
    items = data if isinstance(data, list) else data.get('commands', []) if isinstance(data, dict) else []
    done = 0
    for item in items:
        meta = item.get('metadata', {}) if isinstance(item, dict) else {}
        status = meta.get('status')
        if status == 'COMPLETED':
            done += 1
        if status in ('FAILED', 'WARNED'):
            found = True
            cmd = item.get('command', {})
            key = next(iter(cmd), '?') if isinstance(cmd, dict) else '?'
            detail = json.dumps(cmd.get(key, {}), ensure_ascii=False)[:240] if isinstance(cmd, dict) else ''
            err = meta.get('error') or {}
            msg = err.get('message') if isinstance(err, dict) else str(err)
            print(f'  {status} at step {done + 1}: {key} {detail}')
            if msg:
                print(f'  message: {str(msg)[:400]}')
    print(f'  ({name}: {done} steps completed)')
if not found:
    print('  no failed step recorded in the command files')
PY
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
