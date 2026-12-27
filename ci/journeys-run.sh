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
# The emulator gets the cores and memory this runner can spare (it says how many it has), its
# sound goes through PulseAudio's socket named in PULSE_SERVER (a short private path: a Unix
# socket path holds at most 108 characters), and the journeys start once the phone has settled
# after its first boot. What the run needs to explain itself is kept with the report:
# resources.log (the runner's and the phone's load and free memory every 20 s), logcat.log (the
# phone's log; its end), anr.txt (Android's "isn't responding" records, with their reason and CPU
# use), pulse-clients.txt (who was connected to the sound).
#
# Run 4: the emulator runs its windowed build with the window hidden on a virtual screen (Xvfb):
# its headless build (-no-window) has no PulseAudio driver, so the phone had no sound in run 3.
# Where that build cannot start, the emulator starts without a window as before, and the report
# says the phone's sound is then only reported. LiveKit's own log (its container's output) is kept
# with the server's logs (server/livekit.log).
#
# Every secret of this server is made new on the runner and dies with it; the test accounts'
# password and anything that looks like a key or token are taken out of the logs this keeps, and
# out of what this prints (a public repository's run log can be read by anyone); the password is
# also masked in the run log.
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

# --- what runs next to the journeys: the resource samples, the phone's log, the emulator ----------
SAMPLER_PID=""
LOGCAT_PID=""
EMU_PID=""
XVFB_PID=""
PHONE_ADB="$WORK/phone-adb" # adb's path, written once the phone has booted (the samples read it)

# Every 20 s: the runner's load, free memory and swap, its busiest processes, and the phone's load.
# resources.tsv holds the numbers (seconds, load, free MB, swap MB, phone load) for the summary.
sample_resources() {
  local mem phone
  while :; do
    mem="$(awk '/^MemAvailable:/ {a = $2} /^SwapTotal:/ {t = $2} /^SwapFree:/ {f = $2} END {printf "%d %d", a / 1024, (t - f) / 1024}' /proc/meminfo)"
    phone="-"
    if [ -s "$PHONE_ADB" ]; then
      phone="$(timeout 5 "$(cat "$PHONE_ADB")" -s emulator-5554 shell cat /proc/loadavg 2>/dev/null | tr -d '\r' | cut -d' ' -f1)"
      phone="${phone:--}"
    fi
    printf '%s %s %s %s\n' "$SECONDS" "$(cut -d' ' -f1 /proc/loadavg)" "$mem" "$phone" >> "$OUTDIR/resources.tsv"
    {
      printf '%s  load %s  free %s MB  swap used %s MB  phone load %s\n' "$(date -u +%H:%M:%S)" "$(cut -d' ' -f1-3 /proc/loadavg)" "${mem% *}" "${mem#* }" "$phone"
      top -b -n 2 -d 1 -o %CPU -e m -w 160 2>/dev/null | awk '/^ *PID /{f++; next} f==2' | head -n 5 \
        | awk '{ mb = $6 + 0; if ($6 ~ /g$/) mb *= 1024; if ($6 ~ /t$/) mb *= 1048576
                 printf "    %5s%% cpu %6.0f MB  %s\n", $9, mb, $12 }'
    } >> "$OUTDIR/resources.log"
    sleep 19
  done
}

stop_sampler() { [ -n "$SAMPLER_PID" ] && kill "$SAMPLER_PID" 2>/dev/null; SAMPLER_PID=""; }
stop_logcat() { [ -n "$LOGCAT_PID" ] && kill "$LOGCAT_PID" 2>/dev/null; LOGCAT_PID=""; }
stop_emulator() {
  [ -n "$EMU_PID" ] || return 0
  adb emu kill >/dev/null 2>&1 || kill "$EMU_PID" 2>/dev/null
  for _ in $(seq 1 20); do kill -0 "$EMU_PID" 2>/dev/null || break; sleep 1; done
  kill -9 "$EMU_PID" 2>/dev/null
  EMU_PID=""
  return 0
}
stop_background() {
  stop_sampler
  stop_logcat
  stop_emulator
  [ -n "$XVFB_PID" ] && kill "$XVFB_PID" 2>/dev/null
  XVFB_PID=""
  return 0
}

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

# What redact and scrub take out: the accounts' password, keys, tokens, passwords, database addresses.
# shellcheck disable=SC2016 # Perl's own $variables, not the shell's
REDACT_PERL='
    BEGIN { $| = 1; $s = $ENV{JOURNEYS_SECRET} // "" }
    s/\Q$s\E/«redacted»/g if length $s;
    s/\b(API[A-Za-z0-9]{6,})(\s*:\s*)\S+/$1$2«redacted»/g;
    s/((?:KEY|SECRET|TOKEN|PASSWORD|PEPPER)[A-Z_]*\s*[=:]\s*)\S+/$1«redacted»/gi;
    s/eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_.-]+/«token»/g;
    s{(postgres(?:ql)?|redis)://[^\s"]+}{$1://«redacted»}g;
    s/("(?:password|token|accessToken|refreshToken|secret|csrfToken)"\s*:\s*)"[^"]*"/$1"«redacted»"/gi;
'
accounts_secret() { [ -f "$TREE/.journeys/phone.env" ] && sed -n 's/^E2E_PASSWORD=//p' "$TREE/.journeys/phone.env"; return 0; }
redact() { # every text file under $1
  JOURNEYS_SECRET="$(accounts_secret)" find "$1" -type f \( -name '*.txt' -o -name '*.log' -o -name '*.json' -o -name '*.xml' -o -name '*.yaml' \) \
    -exec perl -pi -e "$REDACT_PERL" {} + 2>/dev/null || true
}
scrub() { # what this prints into the run log, the same way
  JOURNEYS_SECRET="$(accounts_secret)" perl -pe "$REDACT_PERL"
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

  # --- the runner: what it has, and what it does during the run --------------------------------------
  local cores mem_mb swap_mb
  cores="$(nproc)"
  mem_mb="$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)"
  swap_mb="$(awk '/^SwapTotal:/ {print int($2 / 1024)}' /proc/meminfo)"
  note "Runner: $cores CPU core(s) ($(grep -m 1 '^model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ *//')), $mem_mb MB memory, $swap_mb MB swap, $(df -BG --output=avail / | tail -n 1 | tr -d ' ') free on /, /dev/kvm $([ -e /dev/kvm ] && echo present || echo MISSING)."
  : > "$OUTDIR/resources.tsv"
  : > "$OUTDIR/resources.log"
  rm -f "$PHONE_ADB"
  sample_resources &
  SAMPLER_PID=$!
  trap stop_background EXIT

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
    tail -n 30 "$OUTDIR/stack.log" | scrub
    collect
    fail "the stack did not come up (stack.log)."
  fi
  # The accounts' password stays out of the run log, wherever it would show (GitHub masks it).
  local password
  password="$(accounts_secret)"
  [ -n "$password" ] && echo "::add-mask::$password"
  grep -E '^\[(journeys|peer)\] ' "$OUTDIR/stack.log" | grep -v 'accounts ready:' | sed 's/^/  /' | scrub | tee -a "$REPORT"

  # --- the sound -----------------------------------------------------------------------------------
  # A PulseAudio of its own, without the desktop's default modules: its socket in a short private
  # folder (mode 700, so anonymous clients are this user's only), named in PULSE_SERVER for the
  # emulator, pactl and parec alike; no client has to find a default socket or a cookie.
  echo "PulseAudio ..."
  local phone_sound="${PHONE_SOUND:-required}"
  if { sudo apt-get install -y -q pulseaudio pulseaudio-utils \
    || { sudo apt-get update -q && sudo apt-get install -y -q pulseaudio pulseaudio-utils; }; } > "$OUTDIR/apt.log" 2>&1; then
    local pa_dir pa_socket
    pa_dir="$(mktemp -d /tmp/journeys-pa.XXXXXX)"
    chmod 700 "$pa_dir"
    pa_socket="$pa_dir/native"
    if pulseaudio --check 2> /dev/null; then pulseaudio --kill 2> /dev/null || true; sleep 1; fi
    pulseaudio --daemonize=yes -n --exit-idle-time=-1 --log-level=info --log-target=file:"$OUTDIR/pulseaudio.log" \
      --load="module-native-protocol-unix socket=$pa_socket auth-anonymous=1" \
      --load="module-null-sink sink_name=journeys_out sink_properties=device.description=journeys_out" \
      --load="module-sine-source source_name=journeys_mic frequency=440" > "$OUTDIR/pulseaudio-start.log" 2>&1 || true
    export PULSE_SERVER="unix:$pa_socket"
    for _ in $(seq 1 20); do pactl info > /dev/null 2>&1 && break; sleep 0.5; done
    if pactl info > /dev/null 2>&1 && pactl set-default-sink journeys_out && pactl set-default-source journeys_mic; then
      note "Sound: PulseAudio $(pulseaudio --version | awk '{print $2}') on $PULSE_SERVER, an output the journeys listen to and a 440 Hz tone as the microphone."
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
  # From Android 15 on the emulator has 16 KB memory pages, like the phones Google Play asks for.
  [ "$api" -lt 35 ] || image="system-images;android-$api;google_apis_ps16k;x86_64"
  yes 2>/dev/null | "$sdkmanager" --licenses >/dev/null 2>&1 || true
  "$sdkmanager" --install "emulator" "platform-tools" "$image" > "$OUTDIR/sdkmanager.log" 2>&1 || fail "the emulator or the system image could not be installed."
  export PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/emulator:$PATH"
  export ANDROID_AVD_HOME="$WORK/avd"
  mkdir -p "$ANDROID_AVD_HOME"
  [ "$api" -lt 35 ] || larger_sound_buffer "$ANDROID_HOME/$(printf '%s' "$image" | tr ';' '/')" > "$OUTDIR/sound-buffer.log" 2>&1 || true
  echo no | "$avdmanager" create avd -n journeys -k "$image" -d pixel_6 --force > "$OUTDIR/avd.log" 2>&1 || fail "the emulator profile could not be created."
  # What the runner can spare: the server, LiveKit, the database, Chrome and Maestro run next to the
  # phone, and a phone that waits for the processor shows "isn't responding" (run 2: 2 cores, 4 GB).
  local emu_cores=2 emu_ram=2048
  [ "$cores" -ge 4 ] && emu_cores=4
  if [ "$mem_mb" -ge 14000 ]; then emu_ram=4096; elif [ "$mem_mb" -ge 6000 ]; then emu_ram=3072; fi
  # Sound in and out, the emulator's own moving test pictures as both cameras, cores and memory.
  local avd_ini="$ANDROID_AVD_HOME/journeys.avd/config.ini"
  sed -i -E '/^(hw\.ramSize|hw\.cpu\.ncore|disk\.dataPartition\.size|hw\.keyboard|hw\.audioInput|hw\.audioOutput|hw\.camera\.front|hw\.camera\.back)=/d' "$avd_ini"
  printf 'hw.ramSize=%s\nhw.cpu.ncore=%s\ndisk.dataPartition.size=6G\nhw.keyboard=yes\nhw.audioInput=yes\nhw.audioOutput=yes\nhw.camera.front=emulated\nhw.camera.back=emulated\n' \
    "$emu_ram" "$emu_cores" >> "$avd_ini"

  local maestro_version="${MAESTRO_VERSION:-1.40.0}"
  curl -fsSL --retry 3 -o "$WORK/maestro.zip" "https://github.com/mobile-dev-inc/maestro/releases/download/cli-$maestro_version/maestro.zip" || fail "Maestro $maestro_version could not be downloaded."
  unzip -q -o "$WORK/maestro.zip" -d "$WORK"
  export PATH="$WORK/maestro/bin:$PATH"
  export MAESTRO_CLI_NO_ANALYTICS=1 MAESTRO_CLI_ANALYSIS_NOTIFICATION_DISABLED=true MAESTRO_DISABLE_UPDATE_CHECK=true

  export ANDROID_SERIAL=emulator-5554
  adb start-server >/dev/null 2>&1
  # -cores only where this emulator knows it (hw.cpu.ncore in the profile says the same).
  local core_flag=()
  emulator -help 2>&1 | grep -qE '^[[:space:]]*-cores[[:space:]]' && core_flag=(-cores "$emu_cores")
  # From Android 15 on the phone's microphone is the tone Android's own sound driver for emulators can make
  # (300 Hz): on Android 16 what the emulator recorded from PulseAudio arrived as silence, in a voice message
  # and in a call. Everything above the driver stays as on a phone: Android's recording and the app.
  local mic_flag=()
  [ "$api" -lt 35 ] || mic_flag=(-append-userspace-opt androidboot.audio.tinyalsa.simulate_input=1)

  # The emulator's windowed build, its window hidden on a virtual screen: -no-window starts its
  # headless build, which has no PulseAudio driver ("Could not init `pa' audio driver", run 3).
  local modes=(headless) screen=""
  if emulator -help 2>&1 | grep -qE '^[[:space:]]*-qt-hide-window[[:space:]]'; then
    if { sudo apt-get install -y -q xvfb libxkbfile1 libxcb-cursor0 \
      || { sudo apt-get update -q && sudo apt-get install -y -q xvfb libxkbfile1 libxcb-cursor0; } \
      || sudo apt-get install -y -q xvfb; } >> "$OUTDIR/apt.log" 2>&1 && command -v Xvfb > /dev/null; then
      Xvfb :99 -screen 0 1280x1024x24 -nolisten tcp > "$OUTDIR/xvfb.log" 2>&1 &
      XVFB_PID=$!
      for _ in $(seq 1 20); do [ -e /tmp/.X11-unix/X99 ] && break; sleep 0.5; done
      if kill -0 "$XVFB_PID" 2>/dev/null && [ -e /tmp/.X11-unix/X99 ]; then
        screen=":99"
        modes=(window headless)
      else
        note "Emulator: the virtual screen (Xvfb) did not start (xvfb.log); the emulator runs without a window."
      fi
    else
      note "Emulator: the virtual screen (Xvfb) could not be installed (apt.log); the emulator runs without a window."
    fi
    # The libraries the windowed build needs that this runner lacks (it brings most of its own).
    local emu_dir="$ANDROID_HOME/emulator" missing
    missing="$(LD_LIBRARY_PATH="$emu_dir/lib64:$emu_dir/lib64/qt/lib" ldd "$emu_dir/qemu/linux-x86_64/qemu-system-x86_64" 2>/dev/null | awk '/not found/ {print $1}' | tr '\n' ' ')"
    [ -n "$missing" ] && note "Emulator: libraries its windowed build does not find here: $missing"
  else
    note "Emulator: this emulator has no -qt-hide-window; it runs without a window."
  fi

  # With sound (no -no-audio): the emulator plays into PulseAudio and records its default input,
  # through the server PULSE_SERVER names (QEMU_PA_SERVER is QEMU's own name for it).
  local mode booted=no window_flag
  : > "$OUTDIR/emulator.log"
  for mode in "${modes[@]}"; do
    if [ "$mode" = window ]; then window_flag=-qt-hide-window; else window_flag=-no-window; fi
    echo "=== $(date -u +%H:%M:%S) emulator $window_flag" >> "$OUTDIR/emulator.log"
    DISPLAY="$screen" QEMU_AUDIO_DRV=pa QEMU_PA_SERVER="${PULSE_SERVER:-}" emulator -avd journeys -port 5554 "$window_flag" -no-boot-anim -no-snapshot \
      -allow-host-audio -gpu swiftshader_indirect -accel on "${core_flag[@]}" "${mic_flag[@]}" -memory "$emu_ram" >> "$OUTDIR/emulator.log" 2>&1 &
    EMU_PID=$!
    for _ in $(seq 1 120); do
      kill -0 "$EMU_PID" 2>/dev/null || break
      [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] && { booted=yes; break; }
      sleep 5
    done
    [ "$booted" = yes ] && break
    stop_emulator
    rm -f "$ANDROID_AVD_HOME"/journeys.avd/*.lock
    [ "$mode" = window ] && note "Emulator: its windowed build did not start (emulator.log); started again without a window."
  done
  [ "$booted" = yes ] || { collect; fail "the emulator did not start (see emulator.log)."; }
  if [ "$mode" = headless ] && [ "$phone_sound" = required ]; then
    note "Emulator: without a window it has no sound, so the phone's sound is only reported in this run;"
    note "  a run like this cannot pass V17-08's sound both ways."
    phone_sound=report
  fi
  # The phone's log from its boot on (logcat.log; anr.txt takes Android's "isn't responding" records from it).
  adb logcat -v threadtime -b main,system,crash,events > "$OUTDIR/logcat.log" 2>&1 &
  LOGCAT_PID=$!
  command -v adb > "$PHONE_ADB"
  for key in window_animation_scale transition_animation_scale animator_duration_scale; do adb shell settings put global "$key" 0 >/dev/null 2>&1; done
  note "Emulator: Android $(adb shell getprop ro.build.version.release | tr -d '\r') (API $api), Pixel 6 profile, $emu_cores cores$([ "${#core_flag[@]}" -eq 0 ] && echo ' (profile only)'), $emu_ram MB, emulated cameras, $([ "$mode" = window ] && echo 'window hidden on a virtual screen' || echo 'no window'), Maestro $maestro_version."

  if [ "$api" -ge 35 ]; then
    if [ "$(adb shell getprop ro.boot.audio.tinyalsa.simulate_input 2>/dev/null | tr -d '\r')" = 1 ]; then
      note "Phone's microphone: the 300 Hz tone of Android's own sound driver, not the one from PulseAudio."
    else
      note "Phone's microphone: from PulseAudio; the tone of Android's own sound driver could NOT be switched on."
    fi
    # Only the phone's root reads this setting; a plain "adb shell getprop" gets an empty answer.
    case "$(timeout 20 adb shell su 0 getprop ro.hardware.audio.tinyalsa.period_size_multiplier 2>/dev/null | tr -d '\r')" in
      16) note "Phone's loudspeaker: with the larger buffer, so a busy runner does not silence it." ;;
      "") note "Phone's loudspeaker: the phone does not say how large its buffer is; the image: $(tail -n 1 "$OUTDIR/sound-buffer.log" 2>/dev/null | cut -c1-200)." ;;
      *) note "Phone's loudspeaker: the larger buffer could NOT be set ($(tail -n 1 "$OUTDIR/sound-buffer.log" 2>/dev/null | cut -c1-200)); its sound may stop." ;;
    esac
  fi

  # A first boot keeps the phone busy for a while (package optimisation, Google services): the
  # journeys start once its load is down to its cores, or after 4 minutes.
  local settle_start=$SECONDS phone_load=""
  while [ $((SECONDS - settle_start)) -lt 240 ]; do
    phone_load="$(timeout 10 adb shell cat /proc/loadavg 2>/dev/null | tr -d '\r' | cut -d' ' -f1)"
    [ -n "$phone_load" ] && awk -v l="$phone_load" -v c="$emu_cores" 'BEGIN { exit !(l <= c) }' && break
    sleep 10
  done
  note "Phone settled: $((SECONDS - settle_start)) s after boot, load ${phone_load:-unknown} on $emu_cores cores."

  if pactl info > /dev/null 2>&1; then
    pulse_clients "after the emulator's boot"
    if pactl list clients 2>/dev/null | grep -qiE 'application\.(name|process\.binary) = "[^"]*(qemu|emulator)'; then
      note "Emulator sound: connected to PulseAudio."
    else
      note "Emulator sound: NOT connected to PulseAudio (pulse-clients.txt). What the emulator said about sound, and its sound library:"
      grep -iE 'audio|pulse|pa_' "$OUTDIR/emulator.log" | sort | uniq -c | head -n 8 | sed 's/^ */  /' | tee -a "$REPORT"
      local qemu_bin
      while read -r qemu_bin; do
        [ -n "$qemu_bin" ] || continue
        note "  $(basename "$qemu_bin"): $(ldd "$qemu_bin" 2>/dev/null | grep -i pulse | awk '{print $1 " → " $3}' | tr '\n' ' ')$(grep -c -a 'libpulse' "$qemu_bin" 2>/dev/null) mention(s) of libpulse"
      done < <(find "$ANDROID_HOME/emulator/qemu" -maxdepth 2 -type f -name 'qemu-system-x86_64*' 2>/dev/null | sort)
      note "  The emulator's own: $(find "$ANDROID_HOME/emulator" -name 'libpulse*' 2>/dev/null | sed "s#$ANDROID_HOME/##" | tr '\n' ' ')"
      note "  The system's: $(find /usr/lib/x86_64-linux-gnu -maxdepth 1 -name 'libpulse.so.*' 2>/dev/null | tr '\n' ' ')"
    fi
  fi
  adb install -r "$BUNDLE/apks/journey.apk" > "$OUTDIR/install.log" 2>&1 || { collect; fail "the journey APK could not be installed (install.log)."; }

  # --- the journeys --------------------------------------------------------------------------------
  local status=0
  (cd "$TREE" && APP_ID=com.classroom.app.dev JOURNEYS_HOST="$host" JOURNEYS_PHONE_SOUND="$phone_sound" \
    bash apps/mobile/e2e/journeys.sh --rounds "$rounds" --output "$OUTDIR/journeys" ${ONLY:+--only "$ONLY"}) 2>&1 | scrub | tee "$OUTDIR/journeys.log"
  status="${PIPESTATUS[0]}"
  collect
  note ""
  if [ -f "$OUTDIR/journeys/journeys-report.txt" ]; then
    sed 's/^/  /' "$OUTDIR/journeys/journeys-report.txt" | scrub | tee -a "$REPORT"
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
# Into the report: the runner's resources during the run, and the phone's "isn't responding" records.
collect() {
  stop_sampler
  stop_logcat
  mkdir -p "$OUTDIR/server"
  cp "$TREE"/.journeys/logs/*.log "$OUTDIR/server/" 2>/dev/null || true
  # LiveKit's own log, its container's output: who joined, which tracks went where.
  if command -v docker > /dev/null; then
    local container
    : > "$OUTDIR/server/livekit.log"
    while read -r container; do
      [ -n "$container" ] || continue
      { echo "=== $container"; docker logs --timestamps "$container" 2>&1; } >> "$OUTDIR/server/livekit.log"
    done < <(docker ps -a --format '{{.Names}}' 2>/dev/null | grep -i livekit)
    [ -s "$OUTDIR/server/livekit.log" ] || echo "No LiveKit container was found (docker ps -a)." > "$OUTDIR/server/livekit.log"
  fi
  find "$OUTDIR" -path '*/.maestro/*' -type f -name '*.png' ! -name '*❌*' -delete 2>/dev/null || true
  find "$OUTDIR" -name 'sound-*.raw' -delete 2>/dev/null || true
  [ -n "${PULSE_SERVER:-}" ] && pactl info > /dev/null 2>&1 && pulse_clients "at the end of the run"
  if [ -s "$OUTDIR/resources.tsv" ]; then
    note "$(awk -v c="$(nproc)" 'NF >= 5 { n++; if ($2 > l) l = $2; if (m == "" || $3 < m) m = $3; if ($4 > s) s = $4; if ($5 != "-" && $5 > p) p = $5 }
      END { printf "Runner during the run (%d samples, resources.log): highest load %.1f on %d core(s), least free memory %d MB, most swap used %d MB, highest phone load %s.", n, l, c, m, s, (p == "" ? "-" : p) }' "$OUTDIR/resources.tsv")"
  fi
  if [ -s "$OUTDIR/logcat.log" ]; then
    { grep -A 45 'ActivityManager: ANR in ' "$OUTDIR/logcat.log" | grep -E 'ActivityManager: |^--$'
      echo
      grep -E ' am_anr *: ' "$OUTDIR/logcat.log"; } > "$OUTDIR/anr.txt" 2>/dev/null
    local anrs
    anrs="$(grep -c 'ActivityManager: ANR in ' "$OUTDIR/logcat.log")"
    if [ "$anrs" -gt 0 ]; then
      note "Phone: $anrs \"isn't responding\" record(s) in its log (anr.txt), the first ones:"
      awk '/ActivityManager: ANR in / { t = $2; sub(/.*ActivityManager: /, ""); a = $0 }
           /ActivityManager: Reason: / && a != "" { sub(/.*ActivityManager: Reason: /, ""); printf "  %s %s — %s\n", substr(t, 1, 8), a, substr($0, 1, 160); a = "" }' \
        "$OUTDIR/logcat.log" | head -n 6 | tee -a "$REPORT"
    else
      note "Phone: no \"isn't responding\" record in its log."
    fi
    note "Phone's loudspeaker: $(grep -ac 'pcm_writei failed' "$OUTDIR/logcat.log") write(s) its sound card did not take."
    # The log's last 150,000 lines stay (the records above come from all of it).
    if [ "$(wc -l < "$OUTDIR/logcat.log")" -gt 150000 ]; then
      tail -n 150000 "$OUTDIR/logcat.log" > "$OUTDIR/logcat.tail" && mv -f "$OUTDIR/logcat.tail" "$OUTDIR/logcat.log"
    fi
  fi
  redact "$OUTDIR"
}

# Android 16's kernel (6.6) reads the emulator's sound card modulo one buffer, and the image's buffer holds 44 ms:
# when a busy runner plays all of it before Android looks, Android sees no progress, sends nothing more and the
# output stays silent until it is closed ("pcm_writei failed ... I/O error", ten times a second). With eight times
# the buffer that takes a pause of a third of a second. The size is a setting of the image's vendor partition, which
# no checksum guards; it is changed in this runner's own copy, at the same length, before the phone starts.
larger_sound_buffer() { # FOLDER of the system image; prints where it was changed
  python3 - "$1" << 'PYTHON'
import mmap, pathlib, sys

NAME = b"ro.hardware.audio.tinyalsa."
OLD = NAME + b"period_size_multiplier=2\n" + NAME + b"host_latency_ms=80\n"
NEW = NAME + b"period_size_multiplier=16\n" + NAME + b"host_latency_ms=8\n"
said = []
for name in ("system.img", "vendor.img"):
    path = pathlib.Path(sys.argv[1]) / name
    if not path.is_file():
        continue
    with path.open("r+b") as file, mmap.mmap(file.fileno(), 0) as data:
        at, count = data.find(OLD), 0
        while at >= 0:
            data[at:at + len(OLD)] = NEW
            count += 1
            at = data.find(OLD, at + len(NEW))
        said.append(f"{name} {count or ('has it' if data.find(NEW) >= 0 else 'without this setting')}")
print(", ".join(said) or "no image file")
PYTHON
}

pulse_clients() { # WHEN: PulseAudio's clients and its playing and recording streams, into pulse-clients.txt
  {
    echo "== $1 ($(date -u +%H:%M:%S), $PULSE_SERVER)"
    pactl list clients 2>&1 | grep -E '^Client #|application\.name|application\.process\.binary'
    echo "-- playing (sink inputs):"
    pactl list short sink-inputs 2>&1
    echo "-- recording (source outputs):"
    pactl list short source-outputs 2>&1
    echo
  } >> "$OUTDIR/pulse-clients.txt"
}

case "${1:-}" in
  fetch) fetch ;;
  run) run ;;
  *) echo "usage: bash ci/journeys-run.sh fetch|run" >&2; exit 2 ;;
esac
