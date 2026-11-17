#!/usr/bin/env bash
# =============================================================================
# android-emulator.sh — an Android phone in the builder Codespace, in your browser (V12-22)
#
# Needs /dev/kvm in this Codespace (builder-kvm-enable.sh and a container rebuild) and the APKs of
# bash build-apk.sh. The first start sets up (about 10 minutes, about 6 GB):
#   - a small desktop you open in the browser (TigerVNC + noVNC on port 6080),
#   - the Android emulator and an Android 14 image (Google APIs, x86_64) in the builder's SDK,
#   - a virtual Pixel 6 under /workspaces/.classroom-android/avd (kept across rebuilds).
# Every start then: unlocks /dev/kvm for you, starts the desktop and the phone, installs the
# newest app-development-release.apk and opens the app.
#
# The app talks to the main Codespace's server: run  bash phone-test.sh  in a second terminal
# while you test (it opens port 4000 of the main Codespace and closes it again).
#
#   bash android-emulator.sh           start (sets up the first time)
#   bash android-emulator.sh --stop    stops the phone and the desktop (frees about 4 GB of RAM)
#   bash android-emulator.sh --reset   a factory-new phone (the app's data and sign-in go), then start
#
# Do not run it at the same time as build-apk.sh: both need a lot of memory.
# =============================================================================
set -uo pipefail
export LC_ALL=C

MODE=start
case "${1:-}" in
  "") ;;
  --stop) MODE=stop ;;
  --reset) MODE=reset ;;
  -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
  *) echo "usage: bash android-emulator.sh [--stop|--reset]" >&2; exit 2 ;;
esac

DIR="${CLASSROOM_ANDROID_DIR:-/workspaces/.classroom-android}"
RUN="$DIR/emulator-run"
LOG="$RUN/logs"
mkdir -p "$LOG"
export ANDROID_AVD_HOME="$DIR/avd"
AVD=classroom-phone
SERIAL=emulator-5556
DISPLAY_NO=1
VNC_PORT=5901
WEB_PORT=6080
IMAGE="system-images;android-34;google_apis;x86_64"
APP_ID=com.classroom.app.dev
APK="/workspaces/classroom-app/apps/mobile/android/app/build/outputs/apk/development/release/app-development-release.apk"

say() { printf '%s\n' "$*"; }
stop() { say ""; say "STOPPED: $*"; exit 1; }
free_kb() { df -Pk "$DIR" | awk 'NR==2 { print $4 }'; }
gb() { awk -v k="$1" 'BEGIN { printf "%.1f", k / 1048576 }'; }

# Offers what can go, one item at a time, until $1 KB are free (for $2); stops if it stays too little.
# Each item is asked for; nothing is removed without a yes.
offer() {
  local path="$1" why="$2" answer size
  [ -e "$path" ] || return 0
  [ "$(free_kb)" -ge "$NEED" ] && return 0
  size="$(du -sh "$path" 2>/dev/null | cut -f1)"
  say ""
  say "$path ($size)"
  say "  $why"
  read -r -p "  Remove it? [y/N] " answer
  case "$answer" in y|Y|yes|j|J|ja) rm -rf -- "${path:?}"; say "  Removed. Free now: $(gb "$(free_kb)") GB." ;; esac
}
make_room() {
  NEED="$1"
  local what="$2" app=/workspaces/classroom-app/apps/mobile
  [ "$(free_kb)" -ge "$NEED" ] && return 0
  say "$what need about $(gb "$NEED") GB free; $(gb "$(free_kb)") GB are free. What can go:"
  offer "$DIR/cargo-target" "The Rust build folder of the encryption library. build-apk.sh keeps the built library in its own cache; only a change of packages/mls-core builds it from scratch again (20–30 minutes)."
  offer "$DIR/gradle/caches/build-cache-1" "Gradle's build cache: the next build-apk.sh compiles everything again (a few minutes longer)."
  for t in "$DIR"/gradle/caches/transforms-*; do
    offer "$t" "Gradle's prepared libraries: rebuilt by the next build-apk.sh (a few minutes longer)."
  done
  offer "$app/android/app/build/intermediates" "Gradle's intermediate files of the last build. The APKs stay; build-apk.sh makes this folder anew anyway. device-tests.sh needs a new build-apk.sh first."
  offer "$app/android/app/.cxx" "The C++ build files of the last build (build-apk.sh makes them anew)."
  offer "$app/shared/build" "The shared Kotlin layer's build files (build-apk.sh makes them anew)."
  offer "/workspaces/device-tests-logs" "The reports of earlier device-test runs (the latest is also in the main Codespace's android-apk folder)."
  [ "$(free_kb)" -ge "$NEED" ] || stop "not enough free space for $what ($(gb "$(free_kb)") GB free, about $(gb "$NEED") GB needed). The largest folders: du -xsh /workspaces/* /workspaces/.classroom-android/* | sort -rh | head"
}

# One setting in the phone's config.ini: an existing line with the key is replaced, not doubled
# (the emulator reads the first one).
set_key() {
  local file="$1" key="$2" value="$3"
  sed -i "/^${key//./\\.}[[:space:]]*=/d" "$file"
  printf '%s=%s\n' "$key" "$value" >> "$file"
}

# The builder's SDK and Java (written by build-apk.sh's SDK set-up).
[ -f "$DIR/env.sh" ] || stop "no Android SDK set up here ($DIR/env.sh): run bash build-apk.sh once first."
set +u
# shellcheck disable=SC1091
. "$DIR/env.sh"
set -u
SDKMANAGER="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
AVDMANAGER="$ANDROID_HOME/cmdline-tools/latest/bin/avdmanager"
ADB="$ANDROID_HOME/platform-tools/adb"
EMULATOR="$ANDROID_HOME/emulator/emulator"
[ -x "$SDKMANAGER" ] || stop "no sdkmanager in $ANDROID_HOME: run bash build-apk.sh once first."

running() { [ -f "$RUN/$1.pid" ] && kill -0 "$(cat "$RUN/$1.pid")" 2>/dev/null; }
kill_pid() {
  if running "$1"; then kill "$(cat "$RUN/$1.pid")" 2>/dev/null; sleep 1; fi
  rm -f -- "${RUN:?}/${1:?}.pid"
}
phone_up() { [ -x "$ADB" ] && "$ADB" -s "$SERIAL" get-state 2>/dev/null | grep -q device; }

stop_all() {
  if phone_up; then "$ADB" -s "$SERIAL" emu kill >/dev/null 2>&1; sleep 3; fi
  kill_pid emulator
  kill_pid websockify
  kill_pid fluxbox
  kill_pid xvnc
  say "Phone and desktop stopped."
}

if [ "$MODE" = stop ]; then stop_all; exit 0; fi

# --- what this needs ----------------------------------------------------------------------
[ -e /dev/kvm ] || stop "this Codespace has no /dev/kvm: run builder-kvm-enable.sh, rebuild the container (F1 → Codespaces: Rebuild Container), then this again."
if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  # Only inside this container, and only until it restarts: the next start does it again.
  sudo chmod 666 /dev/kvm 2>/dev/null || stop "/dev/kvm could not be opened for you (sudo chmod failed)."
fi
[ -f "$APK" ] || stop "no app here yet ($APK): run bash build-apk.sh first."
grep -q 'apiOrigin' /workspaces/classroom-app/apps/mobile/src/config.ts 2>/dev/null \
  || stop "the APK here is older than the one-address change: run bash build-apk.sh again (after phone-gateway-install.sh in the main Codespace)."

# --- 1. the desktop's programs (once; they live in the container, so again after a rebuild) --
if ! command -v Xvnc >/dev/null || ! command -v websockify >/dev/null || ! command -v fluxbox >/dev/null || [ ! -f /usr/share/novnc/vnc.html ]; then
  say "Installing the desktop for the browser and the emulator's libraries (2–3 minutes) ..."
  wanted=(tigervnc-standalone-server novnc websockify fluxbox libpulse0 libnss3 libxcomposite1 libxcursor1 libxdamage1
          libxi6 libxtst6 libxrandr2 libxss1 libxkbfile1 libxkbcommon-x11-0 libxcb-cursor0 libgbm1 libdrm2 libegl1 libgl1
          libasound2t64 libxcb-xinerama0 libxcb-icccm4 libxcb-image0 libxcb-keysyms1 libxcb-render-util0)
  sudo apt-get update -qq >"$LOG/apt.log" 2>&1 || stop "apt-get update failed (see $LOG/apt.log)."
  present=()
  for p in "${wanted[@]}"; do apt-cache show "$p" >/dev/null 2>&1 && present+=("$p"); done
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${present[@]}" >>"$LOG/apt.log" 2>&1 \
    || stop "the desktop's packages could not be installed (see $LOG/apt.log)."
fi

# --- 2. emulator and Android image in the builder's SDK (once) ------------------------------
if [ ! -x "$EMULATOR" ] || [ ! -d "$ANDROID_HOME/system-images/android-34/google_apis/x86_64" ]; then
  make_room $((5 * 1048576)) "the emulator and the Android image"
  say "Installing the Android emulator and the Android 14 image (about 2 GB download, 5–10 minutes) ..."
  yes 2>/dev/null | "$SDKMANAGER" --sdk_root="$ANDROID_HOME" --licenses >/dev/null 2>&1 || true
  "$SDKMANAGER" --sdk_root="$ANDROID_HOME" --install "emulator" "platform-tools" "$IMAGE" >"$LOG/sdkmanager.log" 2>&1 \
    || stop "sdkmanager could not install the emulator or the image (see $LOG/sdkmanager.log)."
fi
"$EMULATOR" -accel-check >"$LOG/accel.log" 2>&1 || { tail -n 5 "$LOG/accel.log"; stop "the emulator cannot use KVM here (see $LOG/accel.log)."; }

# --- 3. the virtual phone (once; --reset makes it new) --------------------------------------
if [ "$MODE" = reset ]; then
  stop_all >/dev/null
  rm -rf -- "${ANDROID_AVD_HOME:?}/${AVD:?}.avd" "${ANDROID_AVD_HOME:?}/${AVD:?}.ini"
  say "The old phone is gone; a new one is set up."
fi
if [ ! -f "$ANDROID_AVD_HOME/$AVD.ini" ]; then
  mkdir -p "$ANDROID_AVD_HOME"
  echo no | "$AVDMANAGER" create avd -n "$AVD" -k "$IMAGE" -d pixel_6 --force >"$LOG/avd.log" 2>&1 \
    || stop "the virtual phone could not be created (see $LOG/avd.log)."
fi
# Every start, so an older phone gets them too: memory, 2 GB of storage (the emulator reserves it
# with 20 % on top), the computer's keyboard as the phone's keyboard, software graphics.
CONFIG="$ANDROID_AVD_HOME/$AVD.avd/config.ini"
[ -f "$CONFIG" ] || stop "the virtual phone's settings are missing ($CONFIG): bash android-emulator.sh --reset"
set_key "$CONFIG" hw.ramSize 3072
set_key "$CONFIG" disk.dataPartition.size 2G
set_key "$CONFIG" hw.keyboard yes
set_key "$CONFIG" hw.gpu.enabled yes
set_key "$CONFIG" hw.gpu.mode swiftshader_indirect
set_key "$CONFIG" showDeviceFrame no

# --- 4. the desktop -------------------------------------------------------------------------
if ! running xvnc; then
  rm -f -- "/tmp/.X${DISPLAY_NO}-lock" "/tmp/.X11-unix/X${DISPLAY_NO}"
  # No VNC password: it only listens inside the container; the browser reaches it through the
  # Codespace's own forwarded port 6080, which only you can open while it is private.
  nohup Xvnc ":$DISPLAY_NO" -geometry 1280x1024 -depth 24 -SecurityTypes None -localhost=1 -rfbport "$VNC_PORT" -AlwaysShared \
    >"$LOG/xvnc.log" 2>&1 &
  echo $! > "$RUN/xvnc.pid"
  sleep 2
  running xvnc || stop "the desktop did not start (see $LOG/xvnc.log)."
fi
if ! running fluxbox; then
  DISPLAY=":$DISPLAY_NO" nohup fluxbox >"$LOG/fluxbox.log" 2>&1 &
  echo $! > "$RUN/fluxbox.pid"
fi
if ! running websockify; then
  nohup websockify --web /usr/share/novnc "$WEB_PORT" "localhost:$VNC_PORT" >"$LOG/websockify.log" 2>&1 &
  echo $! > "$RUN/websockify.pid"
  sleep 1
  running websockify || stop "the browser bridge did not start (see $LOG/websockify.log)."
fi

# --- 5. the phone ---------------------------------------------------------------------------
"$ADB" start-server >/dev/null 2>&1
# Starts the phone and waits until Android is up; 0 when it is.
start_phone() {
  say "Starting the phone (1–3 minutes) ..."
  # -partition-size: the phone's storage in MB. Without it the emulator takes its default of 6 GB
  # (and wants 20 % more free), whatever the settings file says.
  DISPLAY=":$DISPLAY_NO" nohup "$EMULATOR" -avd "$AVD" -port "${SERIAL#emulator-}" -no-audio -no-boot-anim -no-snapshot \
    -gpu swiftshader_indirect -accel on -partition-size 2048 >"$LOG/emulator.log" 2>&1 &
  echo $! > "$RUN/emulator.pid"
  for _ in $(seq 1 72); do
    running emulator || return 1
    [ "$("$ADB" -s "$SERIAL" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] && return 0
    sleep 5
  done
  return 1
}
if ! phone_up; then
  # The first start creates the phone's storage: 2 GB plus the emulator's reserve, and some room.
  [ -f "$ANDROID_AVD_HOME/$AVD.avd/userdata-qemu.img" ] || make_room $((3 * 1048576)) "the phone's storage"
  if ! start_phone; then
    kill_pid emulator
    # The emulator says how much it needs: free that much (asking for each item), then once more.
    need_mb="$(sed -n 's/.*Not enough space to create userdata partition.* need \([0-9]*\)\(\.[0-9]*\)\{0,1\} MB.*/\1/p' "$LOG/emulator.log" | tail -n 1)"
    if [ -n "$need_mb" ]; then
      make_room $(( (need_mb + 512) * 1024 )) "the phone's storage (the emulator asks for $need_mb MB)"
      start_phone || { tail -n 15 "$LOG/emulator.log"; stop "the phone did not start (see $LOG/emulator.log)."; }
    else
      tail -n 15 "$LOG/emulator.log"
      stop "the phone did not start (see $LOG/emulator.log)."
    fi
  fi
fi

# --- 6. the app -----------------------------------------------------------------------------
say "Installing the app ($(date -r "$APK" '+built %Y-%m-%d %H:%M')) ..."
if ! "$ADB" -s "$SERIAL" install -r "$APK" >"$LOG/install.log" 2>&1; then
  if grep -q 'INSTALL_FAILED_UPDATE_INCOMPATIBLE' "$LOG/install.log"; then
    # Signed with another key than the copy on the phone: only a fresh install works.
    "$ADB" -s "$SERIAL" uninstall "$APP_ID" >/dev/null 2>&1
    "$ADB" -s "$SERIAL" install "$APK" >>"$LOG/install.log" 2>&1 || stop "the app could not be installed (see $LOG/install.log)."
    say "  (installed fresh: the earlier copy was signed differently; sign in again)"
  else
    stop "the app could not be installed (see $LOG/install.log)."
  fi
fi
"$ADB" -s "$SERIAL" shell monkey -p "$APP_ID" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1

DOMAIN="${GITHUB_CODESPACES_PORT_FORWARDING_DOMAIN:-app.github.dev}"
cat <<TEXT

The phone is running, with the app open.

  Open it in your browser:
    https://${CODESPACE_NAME:-<this-codespace>}-${WEB_PORT}.${DOMAIN}/vnc.html?autoconnect=1&resize=scale
  (or: Ports tab → port ${WEB_PORT} → the globe icon; if ${WEB_PORT} is not listed: Forward a Port → ${WEB_PORT}).
  The port can stay Private: only you can open it.

  Mouse = finger; your keyboard types into the phone. The phone's buttons (back, home) are in the
  emulator's side bar, or swipe from the bottom edge.

  The app needs the server: in a SECOND terminal here run
    bash phone-test.sh
  and keep it open while you test (it puts the main Codespace's ports back when you press Enter).

  Stop the phone when you are done:   bash android-emulator.sh --stop
  A factory-new phone:                 bash android-emulator.sh --reset
TEXT
