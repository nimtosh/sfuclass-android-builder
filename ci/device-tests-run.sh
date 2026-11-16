#!/usr/bin/env bash
# =============================================================================
# ci/device-tests-run.sh — runs on the GitHub runner of .github/workflows/device-tests.yml
# (Classroom Platform v12.1 · V12-22). Not meant to be run by hand.
#
#   fetch   downloads the release asset device-tests.sh uploaded and decrypts it with the
#           one-run key DEVICE_TESTS_KEY: the APKs, the Maestro flows (apps/mobile/e2e) and the
#           server address
#   run     starts an Android emulator and runs the cells:
#             0. a sign-in probe: the sign-in flow once, then what the screen shows (a
#                screenshot and its texts) and the app's log lines (probe-*.txt, probe-screen.png);
#                and the chat partner (E2E_PEER_EMAIL) signs in once in the preview build, so it has
#                its keys for encrypted chats; that app is removed again afterwards
#             1. the debug build's instrumented tests (am instrument)
#             2. the release build: every Maestro flow
#             3. expired-session, with the preview build as a second installation
#             4. the release build on a small phone screen and on a tablet screen (smoke)
#           and writes device-tests-out/: report.txt and the screenshots of failed flows
#
# The test data comes in as environment variables (repository secrets); the password and the
# email are taken out of every log this writes.
# =============================================================================
set -Euo pipefail
export LC_ALL=C

WORK="$PWD/device-tests-work"
BUNDLE="$WORK/bundle"
OUTDIR="$PWD/device-tests-out"
REPORT="$OUTDIR/report.txt"

note() { printf '%s\n' "$*" | tee -a "$REPORT"; }
fail() { note "STOPPED: $*"; exit 1; }

fetch() {
  mkdir -p "$WORK" "$OUTDIR"
  : "${TAG:?}" "${DEVICE_TESTS_KEY:?the DEVICE_TESTS_KEY secret is missing}"
  gh release download "$TAG" -R "$GITHUB_REPOSITORY" -p 'bundle.tgz.enc' -D "$WORK" --clobber || fail "the release $TAG has no bundle.tgz.enc."
  openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass env:DEVICE_TESTS_KEY -in "$WORK/bundle.tgz.enc" -out "$WORK/bundle.tgz" || fail "the bundle could not be decrypted (DEVICE_TESTS_KEY does not match)."
  mkdir -p "$BUNDLE"
  tar -xzf "$WORK/bundle.tgz" -C "$BUNDLE" || fail "the bundle could not be unpacked."
  rm -f "$WORK/bundle.tgz.enc" "$WORK/bundle.tgz"
  ls -l "$BUNDLE/apks"
}

run() {
  mkdir -p "$OUTDIR"
  : > "$REPORT"
  local api="${API_LEVEL:-34}"
  case "$api" in ''|*[!0-9]*) fail "API level must be a number." ;; esac
  # shellcheck disable=SC1091
  . "$BUNDLE/meta.env"
  note "Classroom device tests (V12-22) — bundle $BUNDLE_STAMP, Android API $api, GitHub runner"

  local missing=() name
  for name in E2E_EMAIL E2E_PASSWORD; do
    [ -n "${!name:-}" ] || missing+=("$name")
  done
  [ "${#missing[@]}" -eq 0 ] || fail "test data secrets missing: ${missing[*]} (device-tests.sh sets them)."

  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$API_URL/healthz" || true)"
  [ "$code" = 200 ] || fail "the server at $API_URL/healthz answered HTTP ${code:-none}: is it running, are ports 4000 and 5173 public?"
  note "Server: $API_URL answers /healthz."

  # --- Java, SDK, emulator, Maestro --------------------------------------------------------
  export JAVA_HOME="${JAVA_HOME_17_X64:-$JAVA_HOME}"
  export PATH="$JAVA_HOME/bin:$PATH"
  export ANDROID_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/usr/local/lib/android/sdk}}"
  local sdkmanager="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
  local avdmanager="$ANDROID_HOME/cmdline-tools/latest/bin/avdmanager"
  [ -x "$sdkmanager" ] || fail "no sdkmanager in $ANDROID_HOME on this runner."
  local image="system-images;android-$api;google_apis;x86_64"
  yes 2>/dev/null | "$sdkmanager" --licenses >/dev/null 2>&1 || true
  "$sdkmanager" --install "emulator" "platform-tools" "$image" > "$OUTDIR/sdkmanager.log" 2>&1 || fail "the emulator or the system image could not be installed."
  export PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/emulator:$PATH"
  export ANDROID_AVD_HOME="$WORK/avd"
  mkdir -p "$ANDROID_AVD_HOME"
  echo no | "$avdmanager" create avd -n classroom -k "$image" -d pixel_6 --force > "$OUTDIR/avd.log" 2>&1 || fail "the emulator profile could not be created."
  printf 'hw.ramSize=4096\ndisk.dataPartition.size=6G\nhw.keyboard=yes\n' >> "$ANDROID_AVD_HOME/classroom.avd/config.ini"

  local maestro_version="${MAESTRO_VERSION:-1.40.0}"
  curl -fsSL --retry 3 -o "$WORK/maestro.zip" "https://github.com/mobile-dev-inc/maestro/releases/download/cli-$maestro_version/maestro.zip" || fail "Maestro $maestro_version could not be downloaded."
  unzip -q -o "$WORK/maestro.zip" -d "$WORK"
  export PATH="$WORK/maestro/bin:$PATH"
  export MAESTRO_CLI_NO_ANALYTICS=1 MAESTRO_CLI_ANALYSIS_NOTIFICATION_DISABLED=true MAESTRO_DISABLE_UPDATE_CHECK=true

  export ANDROID_SERIAL=emulator-5554
  adb start-server >/dev/null 2>&1
  emulator -avd classroom -port 5554 -no-window -no-audio -no-boot-anim -no-snapshot -gpu swiftshader_indirect -accel on -memory 4096 > "$OUTDIR/emulator.log" 2>&1 &
  local emu=$!
  trap 'adb emu kill >/dev/null 2>&1 || kill '"$emu"' 2>/dev/null' EXIT
  local booted=no
  for _ in $(seq 1 120); do
    kill -0 "$emu" 2>/dev/null || break
    [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] && { booted=yes; break; }
    sleep 5
  done
  [ "$booted" = yes ] || fail "the emulator did not start (see emulator.log)."
  for key in window_animation_scale transition_animation_scale animator_duration_scale; do adb shell settings put global "$key" 0 >/dev/null 2>&1; done
  note "Emulator: Android $(adb shell getprop ro.build.version.release | tr -d '\r') (API $api), Pixel 6 profile, Maestro $maestro_version."

  # --- the cells ---------------------------------------------------------------------------
  RESULTS=()
  FAILED_ANY=0
  local apks="$BUNDLE/apks" e2e="$BUNDLE/e2e"

  if [ -z "${ONLY:-}" ]; then
    # 1. Instrumented tests of the debug build.
    adb install -r "$apks/development-debug.apk" > "$OUTDIR/install.log" 2>&1
    adb install -r "$apks/development-debug-androidTest.apk" >> "$OUTDIR/install.log" 2>&1
    adb shell am instrument -w -r com.classroom.app.dev.test/androidx.test.runner.AndroidJUnitRunner > "$OUTDIR/instrumented.log" 2>&1
    local summary
    summary="$(grep -E '^OK \(|^FAILURES!!!|^Tests run:' "$OUTDIR/instrumented.log" | tr -d '\r' | tr '\n' ' ')"
    if grep -q '^OK (' "$OUTDIR/instrumented.log"; then cell "instrumented tests (debug build)" "passed: ${summary% }"
    else cell "instrumented tests (debug build)" "FAILED: ${summary:-no result} (see instrumented.log)"; fi
    adb uninstall com.classroom.app.dev.test >/dev/null 2>&1
    adb uninstall com.classroom.app.dev >/dev/null 2>&1
  fi

  # 2. The release build, every flow (or the one asked for).
  adb install -r "$apks/development-release.apk" >> "$OUTDIR/install.log" 2>&1 || fail "the release APK could not be installed."
  probe "$e2e"
  peer_setup "$e2e" "$apks"
  if [ -n "${ONLY:-}" ]; then
    flows release "$e2e" --only "$ONLY"
  else
    flows release "$e2e"
    # 3. The expired session, with the preview build as the second installation (only for this
    #    flow: both builds open classroom:// links).
    if adb install -r "$apks/preview-release.apk" >> "$OUTDIR/install.log" 2>&1; then
      APP_ID_SECOND=com.classroom.app.preview flows release-expired-session "$e2e" --only expired-session
      adb uninstall com.classroom.app.preview >/dev/null 2>&1
    else
      cell release-expired-session "did not run: the preview APK could not be installed"
    fi
    # 4. Screen sizes.
    adb shell wm size 720x1280 >/dev/null; adb shell wm density 320 >/dev/null
    flows release-small-screen "$e2e" --smoke
    adb shell wm size 1600x2560 >/dev/null; adb shell wm density 320 >/dev/null
    flows release-tablet-screen "$e2e" --smoke
    adb shell wm size reset >/dev/null; adb shell wm density reset >/dev/null
  fi

  # --- report ------------------------------------------------------------------------------
  adb logcat -d -b crash -v time > "$OUTDIR/crash.txt" 2>/dev/null
  # Maestro's screenshots of steps that passed are not needed; the probe's screen stays.
  find "$OUTDIR" -path '*/.maestro/*' -type f -name '*.png' ! -name '*❌*' -delete 2>/dev/null
  redact "$OUTDIR"
  note ""
  note "Device matrix cell: emulator, Android API $api, Pixel 6 profile (GitHub runner)"
  local r
  for r in "${RESULTS[@]}"; do note "  ${r%%|*}: ${r#*|}"; done
  note ""
  note "The debug build runs its instrumented tests here; its Maestro flows need Metro and the source"
  note "tree. Not covered by an emulator: push notifications (need Firebase), audio interruptions by"
  note "calls, low storage, speed on mid-range phones (real devices, V11-45)."
  {
    echo "### Device tests — Android API $api"
    for r in "${RESULTS[@]}"; do echo "- **${r%%|*}**: ${r#*|}"; done
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  [ "$FAILED_ANY" = 0 ]
}

cell() { RESULTS+=("$1|$2"); case "$2" in passed*) ;; *) FAILED_ANY=1 ;; esac; }

# The chat partner signs in once in an app (the preview build, a second installation), which
# creates and publishes its keys for encrypted chats; the encrypted-chat flows need them. The app
# is removed again: expired-session installs it fresh later.
peer_setup() {
  local e2e="$1" apks="$2" app=com.classroom.app.preview
  [ -n "${E2E_PEER_EMAIL:-}" ] && [ -f "$apks/preview-release.apk" ] || return 0
  echo "Chat partner: one sign-in in the app ..."
  adb install -r "$apks/preview-release.apk" >> "$OUTDIR/install.log" 2>&1 || { cell "chat partner setup" "did not run: the preview APK could not be installed"; return; }
  if (cd "$e2e/.." && maestro --device emulator-5554 test -e APP_ID="$app" -e E2E_EMAIL="$E2E_PEER_EMAIL" \
        -e E2E_PASSWORD="$E2E_PASSWORD" -e E2E_FRESH=0 --debug-output "$OUTDIR/peer-setup" e2e/subflows/ensure-signed-in.yaml) > "$OUTDIR/peer-setup.log" 2>&1; then
    # Signed in: a moment in front for the keys to be published.
    sleep 20
    cell "chat partner setup" "passed: signed in once, keys published"
  else
    cell "chat partner setup" "FAILED: the chat partner could not sign in (see peer-setup.log)"
  fi
  adb shell pm clear "$app" >/dev/null 2>&1
  adb uninstall "$app" >/dev/null 2>&1
}

# The sign-in flow once on a fresh installation, then what is on the screen 45 seconds after
# "Enter" (the flow's wait): a screenshot, the texts the screen shows and the app's log lines.
# Not a cell of its own; it tells why sign-in does or does not reach the home screen.
probe() {
  local e2e="$1"
  echo "Probe: sign-in, then the screen ..."
  adb logcat -c >/dev/null 2>&1
  (cd "$e2e/.." && APP_ID=com.classroom.app.dev bash e2e/run.sh --platform android --only sign-in --output "$OUTDIR/probe") > "$OUTDIR/probe-run.log" 2>&1
  adb exec-out screencap -p > "$OUTDIR/probe-screen.png" 2>/dev/null || rm -f "$OUTDIR/probe-screen.png"
  # The texts on the screen (text and content-desc of every element).
  if adb shell uiautomator dump /sdcard/probe-ui.xml >/dev/null 2>&1 && adb pull /sdcard/probe-ui.xml "$WORK/probe-ui.xml" >/dev/null 2>&1; then
    python3 - "$WORK/probe-ui.xml" > "$OUTDIR/probe-ui.txt" <<'PY'
import re, sys, html
xml = open(sys.argv[1], encoding='utf-8', errors='replace').read()
seen = []
for attr in re.findall(r'(?:text|content-desc)="([^"]*)"', xml):
    value = html.unescape(attr).strip()
    if value and value not in seen:
        seen.append(value)
print('Texts on the screen after the sign-in attempt:')
for value in seen:
    print('  ' + value[:200])
PY
  else
    echo "The screen's texts could not be read (uiautomator dump failed)." > "$OUTDIR/probe-ui.txt"
  fi
  # The app's own log lines: JavaScript (ReactNativeJS), crashes, network errors; lines that could
  # carry a token or the password are left out.
  adb logcat -d -v time 2>/dev/null | grep -E 'ReactNativeJS|ReactNative|AndroidRuntime|FATAL|Fatal signal|SIG(SEGV|ABRT|BUS|ILL)|libc|DEBUG|tombstone|crash_dump|UnsatisfiedLink|dlopen|classroom|mls|okhttp|SSL|Unable to resolve' | grep -viE 'bearer |authorization|refresh_?token|access_?token|cookie|password' | tail -n 300 > "$OUTDIR/probe-logcat.txt"
  # Android's crash buffer: every crash of the app, Java or native, with its cause and stack.
  adb logcat -d -b crash -v time > "$OUTDIR/probe-crash.txt" 2>/dev/null
  # The app as it was: the cells after this start from the same installation.
  adb shell am force-stop com.classroom.app.dev >/dev/null 2>&1
}

flows() {
  local name="$1" e2e="$2"; shift 2
  local log="$OUTDIR/flows-$name.log" rc line passed failed skipped shown
  echo "Maestro: $name ..."
  (cd "$e2e/.." && APP_ID=com.classroom.app.dev bash e2e/run.sh --platform android --output "$OUTDIR/$name" "$@") > "$log" 2>&1
  rc=$?
  line="$(grep '^E2E-RESULT ' "$log" | tail -n 1)"
  if [ -z "$line" ]; then cell "$name" "did not run (see flows-$name.log)"; return; fi
  passed="$(sed -n 's/.* passed=\([^ ]*\) failed=.*/\1/p' <<< "$line")"
  failed="$(sed -n 's/.* failed=\([^ ]*\) skipped=.*/\1/p' <<< "$line")"
  # The skipped flows with their reasons ("join-room (needs E2E_ZONE_CODE in e2e/.env)").
  # expired-session runs as its own step (with the second installation), so it is not listed here.
  skipped="$(sed -n 's/^Skipped: //p' "$log" | grep -v '^expired-session (APP_ID_SECOND' | paste -sd ';' - | sed 's/;/; /g')"
  shown="${passed:-none}"
  if [ "$rc" = 0 ] && [ -z "$failed" ]; then
    cell "$name" "passed: ${shown//,/, }${skipped:+ · skipped: $skipped}"
  else
    cell "$name" "FAILED: ${failed//,/, } · passed: ${shown//,/, }${skipped:+ · skipped: $skipped}"
  fi
}

# The password and the email of the test account never stay in a log.
redact() {
  local file
  while IFS= read -r -d '' file; do
    perl -i -pe 'BEGIN { @s = grep { length } map { quotemeta } @ENV{qw(E2E_PASSWORD E2E_EMAIL E2E_PEER_EMAIL)} } for my $s (@s) { s/$s/[redacted]/g }' "$file" 2>/dev/null || true
  done < <(find "$1" -type f \( -name '*.log' -o -name '*.txt' -o -name '*.json' -o -name '*.yaml' \) -print0)
}

case "${1:-}" in
  fetch) fetch ;;
  run) run ;;
  *) echo "Usage: bash ci/device-tests-run.sh fetch|run (from .github/workflows/device-tests.yml)" >&2; exit 2 ;;
esac
