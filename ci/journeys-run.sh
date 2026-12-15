#!/usr/bin/env bash
# =============================================================================
# ci/journeys-run.sh — runs on the GitHub runner of .github/workflows/device-journeys.yml
# (Classroom Platform v17 · V17-08). Not meant to be run by hand.
#
#   fetch   downloads the release asset journeys.sh uploaded and decrypts it with the one-run
#           key DEVICE_JOURNEYS_KEY: the journey APK, the main repository's tree (made by
#           ops/scripts/device-journeys.sh pack) and meta.env; unpacks the tree
#   run     gives this machine the journey address (192.168.77.1), installs the tree's
#           dependencies, starts the server, LiveKit, database and web next to each other
#           (device-journeys.sh up), the sound (PulseAudio: an output the journeys listen to and
#           a 440 Hz tone as the microphone), an Android emulator with sound and cameras, installs
#           the APK and runs apps/mobile/e2e/journeys.sh; writes journeys-out/: report.txt, the
#           journeys' report and the screenshots of failed steps, the server's logs
#
# Every secret of this server is made new on the runner and dies with it; the test accounts'
# password and anything that looks like a key or token are taken out of the logs this keeps.
# =============================================================================
set -Euo pipefail
export LC_ALL=C

WORK="$PWD/journeys-work"
BUNDLE="$WORK/bundle"
TREE="$WORK/tree"
OUTDIR="$PWD/journeys-out"
REPORT="$OUTDIR/report.txt"

note() { printf '%s\n' "$*" | tee -a "$REPORT"; }
fail() { note "STOPPED: $*"; exit 1; }
mkdir -p "$OUTDIR"

fetch() {
  mkdir -p "$WORK"
  : > "$REPORT"
  : "${TAG:?}" "${DEVICE_JOURNEYS_KEY:?the DEVICE_JOURNEYS_KEY secret is missing}"
  gh release download "$TAG" -R "$GITHUB_REPOSITORY" -p 'bundle.tgz.enc' -D "$WORK" --clobber || fail "the release $TAG has no bundle.tgz.enc."
  openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass env:DEVICE_JOURNEYS_KEY -in "$WORK/bundle.tgz.enc" -out "$WORK/bundle.tgz" \
    || fail "the bundle could not be decrypted (DEVICE_JOURNEYS_KEY does not match)."
  rm -f "$WORK/bundle.tgz.enc"
  mkdir -p "$BUNDLE" "$TREE"
  tar -xzf "$WORK/bundle.tgz" -C "$BUNDLE" || fail "the bundle could not be unpacked."
  rm -f "$WORK/bundle.tgz"
  # shellcheck disable=SC1091
  . "$BUNDLE/meta.env"
  [ "$(sha256sum "$BUNDLE/tree.tgz" | cut -d' ' -f1)" = "$TREE_SHA" ] || fail "the tree in the bundle is damaged (checksum differs)."
  tar -xzf "$BUNDLE/tree.tgz" -C "$TREE" || fail "the tree could not be unpacked."
  rm -f "$BUNDLE/tree.tgz"
  ls -l "$BUNDLE/apks"
  echo "Tree: commit $COMMIT, $(find "$TREE" -type f | wc -l) files"
}

redact() { # every text file under $1: keys, tokens, passwords, database addresses; the accounts' password
  local secret=""
  [ -f "$TREE/.journeys/phone.env" ] && secret="$(sed -n 's/^E2E_PASSWORD=//p' "$TREE/.journeys/phone.env")"
  JOURNEYS_SECRET="$secret" find "$1" -type f \( -name '*.txt' -o -name '*.log' -o -name '*.json' -o -name '*.xml' -o -name '*.yaml' \) -exec perl -pi -e '
    BEGIN { $s = $ENV{JOURNEYS_SECRET} // "" }
    s/\Q$s\E/«redacted»/g if length $s;
    s/((?:KEY|SECRET|TOKEN|PASSWORD|PEPPER)[A-Z_]*\s*[=:]\s*)\S+/$1«redacted»/gi;
    s/eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_.-]+/«token»/g;
    s{(postgres(?:ql)?|redis)://[^\s"]+}{$1://«redacted»}g;
    s/("(?:password|token|accessToken|refreshToken|secret|csrfToken)"\s*:\s*)"[^"]*"/$1"«redacted»"/gi;
  ' {} + 2>/dev/null || true
}

run() {
  : > "$REPORT"
  local api="${API_LEVEL:-34}" rounds="${ROUNDS:-2}"
  case "$api" in ''|*[!0-9]*) fail "API level must be a number." ;; esac
  case "$rounds" in [1-9]) ;; *) fail "rounds must be 1 to 9." ;; esac
  case "${ONLY:-}" in *[!a-z,-]*) fail "only takes journey names." ;; esac
  # shellcheck disable=SC1091
  . "$BUNDLE/meta.env"
  note "Classroom device journeys (V17-08) — bundle $BUNDLE_STAMP, commit $COMMIT, Android API $api, $rounds round(s), GitHub runner"
  local host="$JOURNEYS_HOST"

  # --- the journey address: the emulator reaches the machine there, through its own network -----
  if ! ip -o addr show | grep -q " $host/"; then
    if sudo ip link add cls-journeys type dummy 2>/dev/null; then
      sudo ip addr add "$host/32" dev cls-journeys && sudo ip link set cls-journeys up
    else
      sudo ip addr add "$host/32" dev lo
    fi
  fi
  ip -o addr show | grep -q " $host/" || fail "this machine could not take the address $host."
  note "Journey address: $host ($(ip -o addr show | grep " $host/" | awk '{print $2}'))."

  # --- the tree's dependencies and the stack ------------------------------------------------------
  command -v node > /dev/null || fail "no Node.js (the workflow's setup-node step)."
  echo "npm ci ..."
  (cd "$TREE" && HUSKY=0 npm ci --no-audit --no-fund) > "$OUTDIR/npm.log" 2>&1 || { tail -n 25 "$OUTDIR/npm.log"; fail "npm ci failed (npm.log)."; }
  note "Dependencies: Node $(node --version), npm ci done."
  if [ -x /usr/bin/google-chrome ] || [ -x /opt/google/chrome/chrome ]; then
    note "Web side: Google Chrome $(google-chrome --version 2>/dev/null | grep -o '[0-9][0-9.]*' | head -n 1)."
  else
    # The web peer then uses Playwright's own Chromium; it cannot play AAC (the phone records AAC).
    (cd "$TREE" && npx playwright install --with-deps chromium) >> "$OUTDIR/npm.log" 2>&1 || fail "no Google Chrome on this runner and Playwright's Chromium could not be installed."
    note "Web side: no Google Chrome on this runner; Playwright's Chromium (it cannot play the phone's AAC voice messages)."
  fi
  echo "The server, LiveKit, database and web (device-journeys.sh up) ..."
  if ! (cd "$TREE" && JOURNEYS_HOST="$host" JOURNEYS_KT_ROOT_PUBLIC_KEY="$KT_ROOT_PUBLIC_KEY" JOURNEYS_KT_VRF_PUBLIC_KEY="$KT_VRF_PUBLIC_KEY" \
      bash ops/scripts/device-journeys.sh up) > "$OUTDIR/stack.log" 2>&1; then
    tail -n 30 "$OUTDIR/stack.log"
    collect
    fail "the stack did not come up (stack.log)."
  fi
  grep -E '^\[(journeys|peer)\] ' "$OUTDIR/stack.log" | grep -v 'accounts ready:' | sed 's/^/  /' | tee -a "$REPORT"

  # --- the sound -----------------------------------------------------------------------------------
  echo "PulseAudio ..."
  local phone_sound="${PHONE_SOUND:-required}"
  if { sudo apt-get install -y -q pulseaudio pulseaudio-utils \
    || { sudo apt-get update -q && sudo apt-get install -y -q pulseaudio pulseaudio-utils; }; } > "$OUTDIR/apt.log" 2>&1; then
    pulseaudio --check 2> /dev/null || pulseaudio --start --exit-idle-time=-1 --log-target=file:"$OUTDIR/pulseaudio.log" || true
    for _ in $(seq 1 20); do pactl info > /dev/null 2>&1 && break; sleep 0.5; done
    if pactl info > /dev/null 2>&1; then
      pactl load-module module-null-sink sink_name=journeys_out sink_properties=device.description=journeys_out > /dev/null
      pactl set-default-sink journeys_out
      pactl load-module module-sine-source source_name=journeys_mic frequency=440 > /dev/null
      pactl set-default-source journeys_mic
      note "Sound: PulseAudio with an output the journeys listen to and a 440 Hz tone as the microphone."
    else
      note "Sound: PulseAudio did not start; the phone's sound is reported, not required."
      phone_sound=report
    fi
  else
    note "Sound: PulseAudio could not be installed (apt.log); the phone's sound is reported, not required."
    phone_sound=report
  fi

  # --- Java, SDK, emulator, Maestro ----------------------------------------------------------------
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
  echo no | "$avdmanager" create avd -n journeys -k "$image" -d pixel_6 --force > "$OUTDIR/avd.log" 2>&1 || fail "the emulator profile could not be created."
  # Sound in and out, and the emulator's own moving test pictures as both cameras.
  printf 'hw.ramSize=4096\ndisk.dataPartition.size=6G\nhw.keyboard=yes\nhw.audioInput=yes\nhw.audioOutput=yes\nhw.camera.front=emulated\nhw.camera.back=emulated\n' \
    >> "$ANDROID_AVD_HOME/journeys.avd/config.ini"

  local maestro_version="${MAESTRO_VERSION:-1.40.0}"
  curl -fsSL --retry 3 -o "$WORK/maestro.zip" "https://github.com/mobile-dev-inc/maestro/releases/download/cli-$maestro_version/maestro.zip" || fail "Maestro $maestro_version could not be downloaded."
  unzip -q -o "$WORK/maestro.zip" -d "$WORK"
  export PATH="$WORK/maestro/bin:$PATH"
  export MAESTRO_CLI_NO_ANALYTICS=1 MAESTRO_CLI_ANALYSIS_NOTIFICATION_DISABLED=true MAESTRO_DISABLE_UPDATE_CHECK=true

  export ANDROID_SERIAL=emulator-5554
  adb start-server >/dev/null 2>&1
  # With sound (no -no-audio): the emulator plays into PulseAudio and records its default input.
  QEMU_AUDIO_DRV=pa emulator -avd journeys -port 5554 -no-window -no-boot-anim -no-snapshot -allow-host-audio \
    -gpu swiftshader_indirect -accel on -memory 4096 > "$OUTDIR/emulator.log" 2>&1 &
  local emu=$!
  trap 'adb emu kill >/dev/null 2>&1 || kill '"$emu"' 2>/dev/null' EXIT
  local booted=no
  for _ in $(seq 1 120); do
    kill -0 "$emu" 2>/dev/null || break
    [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] && { booted=yes; break; }
    sleep 5
  done
  [ "$booted" = yes ] || { collect; fail "the emulator did not start (see emulator.log)."; }
  for key in window_animation_scale transition_animation_scale animator_duration_scale; do adb shell settings put global "$key" 0 >/dev/null 2>&1; done
  note "Emulator: Android $(adb shell getprop ro.build.version.release | tr -d '\r') (API $api), Pixel 6 profile, emulated cameras, Maestro $maestro_version."
  if pactl info > /dev/null 2>&1; then
    if pactl list clients 2>/dev/null | grep -qiE 'application\.(name|process\.binary) = "[^"]*(qemu|emulator)'; then
      note "Emulator sound: connected to PulseAudio."
    else
      note "Emulator sound: not among PulseAudio's clients yet (each journey measures what the phone plays)."
    fi
  fi
  adb install -r "$BUNDLE/apks/journey.apk" > "$OUTDIR/install.log" 2>&1 || { collect; fail "the journey APK could not be installed (install.log)."; }

  # --- the journeys --------------------------------------------------------------------------------
  local status=0
  (cd "$TREE" && APP_ID=com.classroom.app.dev JOURNEYS_HOST="$host" JOURNEYS_PHONE_SOUND="$phone_sound" \
    bash apps/mobile/e2e/journeys.sh --rounds "$rounds" --output "$OUTDIR/journeys" ${ONLY:+--only "$ONLY"}) 2>&1 | tee "$OUTDIR/journeys.log"
  status="${PIPESTATUS[0]}"
  collect
  note ""
  if [ -f "$OUTDIR/journeys/journeys-report.txt" ]; then
    sed 's/^/  /' "$OUTDIR/journeys/journeys-report.txt" | tee -a "$REPORT"
  else
    note "  The journeys wrote no report (journeys.log)."
  fi
  note ""
  note "Not covered here: a real phone (DR-51, on staging), push notifications, the phone's speaker and"
  note "microphone hardware (the emulator plays into and records from the runner's PulseAudio)."
  {
    echo "### Device journeys — Android API $api, $rounds round(s)"
    grep -E '^round ' "$OUTDIR/journeys/journeys-report.txt" 2>/dev/null | sed -E 's/^(round [0-9]+ [a-z-]+): (passed|FAILED)/- **\1**: \2/' | cut -c1-400
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  [ "$status" = 0 ]
}

# The server's logs and the emulator's, without secrets; Maestro's screenshots of steps that passed go.
collect() {
  mkdir -p "$OUTDIR/server"
  cp "$TREE"/.journeys/logs/*.log "$OUTDIR/server/" 2>/dev/null || true
  find "$OUTDIR" -path '*/.maestro/*' -type f -name '*.png' ! -name '*❌*' -delete 2>/dev/null || true
  find "$OUTDIR" -name 'sound-*.raw' -delete 2>/dev/null || true
  redact "$OUTDIR"
}

case "${1:-}" in
  fetch) fetch ;;
  run) run ;;
  *) echo "usage: bash ci/journeys-run.sh fetch|run" >&2; exit 2 ;;
esac
