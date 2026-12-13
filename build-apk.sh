#!/usr/bin/env bash
# =============================================================================
# build-apk.sh — the Classroom Android builder (Classroom Platform v12.1)
#
# Runs in the second Codespace ("sfuclass-android-builder": a slim Ubuntu
# with Node.js 22 and JDK 17, 4-core, 32 GB). It builds the Android app from
# the current state of the main Codespace, without anything being pushed:
#
#   1. takes the main Codespace's working tree (committed and uncommitted
#      files, without what git ignores) through GitHub's Codespaces connection
#      (one gh codespace ssh session; the data travels inside it, base64),
#      plus only the two key-transparency public keys from apps/web/.env.local
#   2. installs the dependencies, sets up the Android SDK (once), compiles the
#      end-to-end encryption library (packages/mls-core, Rust) for Android
#      (the Rust toolchain is installed once; the result is kept and reused
#      while mls-core does not change) and builds with Gradle: the shared
#      module's tests, the app's unit tests, the development debug APK and the
#      development release APK for a phone (JavaScript inside, signed with this
#      Codespace's debug key); both APKs are checked to contain the library
#   3. copies both APKs and the report back into the main Codespace:
#      /workspaces/sfuclass_08/android-apk/ (ignored by git)
#
# The APKs talk to the main Codespace's server (its forwarded ports 4000 and
# 5173). The app's code stays only in /workspaces/classroom-app here, outside
# this repository: never commit or push from there.
#
# Usage (in the builder Codespace's terminal):
#   bash build-apk.sh                     the main Codespace of nimtosh/sfuclass_08
#   bash build-apk.sh <codespace-name>    a particular one (gh codespace list)
#
# Once per builder Codespace, the GitHub CLI needs access to your Codespaces:
#   env -u GITHUB_TOKEN gh auth login -h github.com -s codespace -w
# =============================================================================
set -Eeuo pipefail
export LC_ALL=C

case "${1:-}" in
  -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
esac

MAIN_REPO="${MAIN_REPO:-nimtosh/sfuclass_08}"
MAIN_PATH="${MAIN_PATH:-/workspaces/sfuclass_08}"
APP_DIR="/workspaces/classroom-app"
LOGDIR="/workspaces/apk-build-logs"
REPORT="/workspaces/apk-build-report.txt"
mkdir -p "$LOGDIR"
: > "$REPORT"

# Codespaces put a repository-scoped token into GITHUB_TOKEN; the Codespaces
# commands need the login made above instead.
GH=(env -u GITHUB_TOKEN -u GH_TOKEN gh)
SECRETS='AKIA[0-9A-Z]{16}|sk_(live|test)_[0-9A-Za-z]+|PRIVATE KEY|xox[abprs]-[0-9A-Za-z-]+|ghp_[0-9A-Za-z]{20,}|github_pat_[0-9A-Za-z_]{20,}|gho_[0-9A-Za-z]{20,}|VITE_KT_'
note() { printf '%s\n' "$*" | tee -a "$REPORT"; }
quote_log() { grep -Ev "$SECRETS" | cut -c1-400 | sed 's/^/  | /' | tee -a "$REPORT" || true; }
stop() { note ""; note "STOPPED: $*"; note "Report: $REPORT — send it."; exit 1; }
free_gb() { df -Pk /workspaces | awk 'NR==2 { printf "%.1f", int($4 / 104857.6) / 10 }'; }
TMP="$(mktemp -d)"
trap 'rm -rf -- "${TMP:?}"' EXIT

note "Classroom Android builder — $(date +%Y%m%d-%H%M%S)"
note "Builder Codespace: ${CODESPACE_NAME:-unknown}, free on /workspaces: $(free_gb) GB"

# -----------------------------------------------------------------------------
# Tools and access
# -----------------------------------------------------------------------------
command -v node >/dev/null 2>&1 || stop "Node.js is missing: this Codespace was not created from the builder's .devcontainer/devcontainer.json."
command -v gh >/dev/null 2>&1 || stop "The GitHub CLI is missing: this Codespace was not created from the builder's .devcontainer/devcontainer.json."
[ -n "${JAVA_HOME:-}" ] && "$JAVA_HOME/bin/java" -version 2>&1 | grep -q 'version "17' || stop "JDK 17 is missing (JAVA_HOME): this Codespace was not created from the builder's .devcontainer/devcontainer.json."

if ! "${GH[@]}" codespace list --limit 1 >/dev/null 2>&1; then
  note ""
  note "The GitHub CLI has no access to your Codespaces yet. Once, in this terminal:"
  note "  env -u GITHUB_TOKEN gh auth login -h github.com -s codespace -w"
  note "(it shows a code; open https://github.com/login/device, enter it, allow). Then: bash build-apk.sh"
  exit 1
fi

# -----------------------------------------------------------------------------
# The main Codespace
# -----------------------------------------------------------------------------
MAIN="${1:-}"
if [ -z "$MAIN" ]; then
  mapfile -t found < <("${GH[@]}" codespace list --repo "$MAIN_REPO" --json name --jq '.[].name' 2>/dev/null | grep -v "^${CODESPACE_NAME:-none}$" || true)
  case "${#found[@]}" in
    0) stop "No Codespace of $MAIN_REPO found (gh codespace list --repo $MAIN_REPO)." ;;
    1) MAIN="${found[0]}" ;;
    *) note "Several Codespaces of $MAIN_REPO:"; printf '  %s\n' "${found[@]}" | tee -a "$REPORT"
       stop "name the one to build from: bash build-apk.sh <codespace-name>" ;;
  esac
fi
note "Main Codespace: $MAIN (it starts if it was stopped)"

# -----------------------------------------------------------------------------
# 1. The working tree of the main Codespace
# -----------------------------------------------------------------------------
echo "Packing and fetching the main Codespace's working tree ..."
# One session does everything: separate sessions (gh codespace cp) do not see each other's files.
# The remote side prints a few facts, then the packed tree and the two keys in base64, between markers.
"${GH[@]}" codespace ssh -c "$MAIN" -- bash -s -- "$MAIN_PATH" >"$TMP/remote.txt" 2>"$LOGDIR/remote.log" <<'REMOTE' || { tail -n 20 "$LOGDIR/remote.log" | quote_log; stop "the main Codespace could not be reached over gh codespace ssh."; }
set -euo pipefail
cd "$1"
# What earlier versions of this script may have left behind.
rm -rf /workspaces/.classroom-transfer /tmp/classroom-src.tgz /tmp/classroom-kt.env
# The folder the APKs come back to ignores itself, so it is never packed or committed.
mkdir -p android-apk && printf '*\n' > android-apk/.gitignore
umask 077
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
git ls-files -co --exclude-standard -z | tar --null --ignore-failed-read -T - -czf "$work/src.tgz" 2>/dev/null
{ grep -E '^VITE_KT_(ROOT|VRF)_PUBLIC_KEY=' apps/web/.env.local 2>/dev/null || true; } > "$work/kt.env"
printf 'commit=%s\n' "$(git rev-parse --short HEAD)"
printf 'subject=%s\n' "$(git log -1 --format=%s | tr -d '\n' | cut -c1-120)"
printf 'uncommitted=%s\n' "$(git status --porcelain | wc -l | tr -d ' ')"
printf 'size=%s\n' "$(du -h "$work/src.tgz" | cut -f1)"
printf 'sha=%s\n' "$(sha256sum "$work/src.tgz" | cut -d' ' -f1)"
echo '--SRC--'; base64 -w 76 "$work/src.tgz"
echo '--KT--'; base64 -w 76 "$work/kt.env"
echo '--END--'
REMOTE
tr -d '\r' < "$TMP/remote.txt" > "$TMP/remote.clean"
commit="$(sed -n 's/^commit=//p' "$TMP/remote.clean")"
[ -n "$commit" ] && grep -qx -- '--END--' "$TMP/remote.clean" || stop "the main Codespace did not answer as expected (see $LOGDIR/remote.log)."
note "Source: commit $commit — $(sed -n 's/^subject=//p' "$TMP/remote.clean"); $(sed -n 's/^uncommitted=//p' "$TMP/remote.clean") uncommitted change(s) included; packed $(sed -n 's/^size=//p' "$TMP/remote.clean")"
want_sha="$(sed -n 's/^sha=//p' "$TMP/remote.clean")"
sed -n '/^--SRC--$/,/^--KT--$/p' "$TMP/remote.clean" | sed '1d;$d' | base64 -d > "$TMP/classroom-src.tgz"
sed -n '/^--KT--$/,/^--END--$/p' "$TMP/remote.clean" | sed '1d;$d' | base64 -d > "$TMP/classroom-kt.env"
rm -f "$TMP/remote.txt" "$TMP/remote.clean"
[ "$(sha256sum "$TMP/classroom-src.tgz" | cut -d' ' -f1)" = "$want_sha" ] || stop "the packed tree arrived damaged (checksum differs); run it again."
rm -rf -- "${APP_DIR:?}"
mkdir -p "$APP_DIR"
tar -xzf "$TMP/classroom-src.tgz" -C "$APP_DIR"
if [ -s "$TMP/classroom-kt.env" ]; then
  # The key-transparency public keys, read by app/build.gradle; values are never printed.
  ( umask 077; cat "$TMP/classroom-kt.env" >> "$APP_DIR/apps/web/.env.local" )
  note "Key-transparency keys: taken from the main Codespace ($(grep -c . "$TMP/classroom-kt.env") of 2)."
else
  note "Key-transparency keys: none in the main Codespace's apps/web/.env.local; the APKs build without them."
fi
cd "$APP_DIR"
[ -d apps/mobile/android ] || stop "the packed tree has no apps/mobile/android."

# -----------------------------------------------------------------------------
# 2. Dependencies, Android SDK, Gradle
# -----------------------------------------------------------------------------
echo "npm install ..."
if ! { npm ci --no-audit --no-fund --ignore-scripts && npm run postinstall --if-present -w @classroom/mobile; } >"$LOGDIR/npm.log" 2>&1; then
  tail -n 25 "$LOGDIR/npm.log" | quote_log
  stop "npm install failed (see $LOGDIR/npm.log)."
fi
note "npm install: done."

echo "Android SDK (downloads about 3 GB the first time) ..."
if ! bash .devcontainer/mobile/scripts/post-create.sh --no-install >"$LOGDIR/android-setup.log" 2>&1; then
  tail -n 20 "$LOGDIR/android-setup.log" | quote_log
  stop "the Android SDK setup did not finish (see $LOGDIR/android-setup.log)."
fi
ENV_FILE="${CLASSROOM_ANDROID_DIR:-/workspaces/.classroom-android}/env.sh"
[ -f "$ENV_FILE" ] || stop "the SDK setup wrote no $ENV_FILE."
set +u
# shellcheck disable=SC1090
. "$ENV_FILE"
set -u
note "Android SDK: $ANDROID_HOME — free now: $(free_gb) GB"

# The end-to-end encryption library: packages/mls-core (Rust) built for Android by the mls-native
# module's own script (uniffi-bindgen-react-native, cargo-ndk). Without it the app still builds, but
# end-to-end encryption stays off ("not available … in this app build"), so it is required here.
MLS_MODULE="apps/mobile/modules/mls-native"
[ -d packages/mls-core ] || stop "packages/mls-core is missing in the main Codespace's tree: the encryption library cannot be built."
TOOLS_DIR="${CLASSROOM_ANDROID_DIR:-/workspaces/.classroom-android}"
export RUSTUP_HOME="$TOOLS_DIR/rustup" CARGO_HOME="$TOOLS_DIR/cargo"
export CARGO_TARGET_DIR="$TOOLS_DIR/cargo-target"
export PATH="$CARGO_HOME/bin:$PATH"
if ! command -v cargo >/dev/null 2>&1; then
  echo "Rust toolchain (once, about 1–2 GB) ..."
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --no-modify-path >"$LOGDIR/rustup.log" 2>&1 \
    || { tail -n 15 "$LOGDIR/rustup.log" | quote_log; stop "the Rust toolchain could not be installed (see $LOGDIR/rustup.log)."; }
fi
# The library is rebuilt only when mls-core or the module's build inputs change.
MLS_KEY="$( { find packages/mls-core "$MLS_MODULE" -type f \
    ! -path '*/target/*' ! -path '*/jniLibs/*' ! -path '*/node_modules/*' ! -path '*/android/build/*' ! -path '*/.cxx/*' -print0 \
    | sort -z | xargs -0 sha256sum; rustc --version 2>/dev/null; } | sha256sum | cut -c1-16)"
MLS_CACHE="$TOOLS_DIR/mls-native-cache/$MLS_KEY.tgz"
if [ -f "$MLS_CACHE" ]; then
  tar -xzf "$MLS_CACHE" -C "$MLS_MODULE"
  note "Encryption library: reused (mls-core unchanged since the last build)."
else
  echo "Encryption library: building packages/mls-core for Android (the first time 15–30 minutes) ..."
  NDK_DIR="$(ls -1d "$ANDROID_HOME"/ndk/* 2>/dev/null | sort -V | tail -n 1)"
  [ -n "$NDK_DIR" ] || stop "no Android NDK in $ANDROID_HOME/ndk (the SDK setup installs it)."
  if ! (cd apps/mobile && ANDROID_NDK_HOME="$NDK_DIR" npm run build:native:android) >"$LOGDIR/mls-native.log" 2>&1; then
    { grep -E '^error|error\[|error:|failed' "$LOGDIR/mls-native.log" | head -n 30; tail -n 15 "$LOGDIR/mls-native.log"; } | quote_log
    stop "the encryption library could not be built (see $LOGDIR/mls-native.log)."
  fi
  mkdir -p "$(dirname "$MLS_CACHE")"
  # Keep the built library and the bindings generated with it; old entries go.
  find "$(dirname "$MLS_CACHE")" -name '*.tgz' -mtime +14 -delete 2>/dev/null || true
  tar -czf "$MLS_CACHE" -C "$MLS_MODULE" android/src/main/jniLibs cpp src
  note "Encryption library: built ($(du -sh "$MLS_MODULE/android/src/main/jniLibs" | cut -f1))."
fi
for abi in arm64-v8a x86_64; do
  [ -f "$MLS_MODULE/android/src/main/jniLibs/$abi/libmls_core_native.a" ] || stop "the encryption library for $abi is missing after the build (see $LOGDIR/mls-native.log)."
done

# The app sends files to <API>/s3 and its live connection to <API>/socket.io, which the main
# repository's server carries in development since phone-gateway-install.sh. An older tree would
# build an app that needs the web dev server and a second port.
grep -q 'apiOrigin' apps/mobile/src/config.ts 2>/dev/null \
  || stop "the main Codespace's code is older than the one-address change: run phone-gateway-install.sh there, then this again."

# The APKs talk to the main Codespace's forwarded ports, not to this builder's.
DOMAIN="${GITHUB_CODESPACES_PORT_FORWARDING_DOMAIN:-app.github.dev}"
export API_URL="${API_URL:-https://${MAIN}-4000.${DOMAIN}}"
export WEB_URL="${WEB_URL:-https://${MAIN}-5173.${DOMAIN}}"
note "Server in the APKs: $API_URL (web: $WEB_URL)"

gradle() {
  local name="$1" log="$LOGDIR/$2"; shift 2
  echo "Gradle: $name (the first run downloads Gradle and the libraries; 20–30 minutes) ..."
  if ! (cd apps/mobile/android && ./gradlew --no-daemon "$@") >"$log" 2>&1; then
    note ""
    note "FAILED: $name. What Gradle reported:"
    # The compiler's and the tools' errors (e: …, error: …), not the list of tasks.
    { grep -E '^e: |error:|What went wrong|^> (A failure|Could not|Failed)|^\* What' "$log" | grep -v '^> Task ' | head -n 60; } | quote_log
    note "Last lines:"
    tail -n 15 "$log" | quote_log
    stop "the Android build failed (log: $log)."
  fi
}
gradle "shared tests, app unit tests, debug APK" gradle-debug.log :shared:jvmTest :app:testDevelopmentDebugUnitTest :app:assembleDevelopmentDebug
gradle "release APK for a phone" gradle-release.log -Pclassroom.debugSignedRelease=true :app:assembleDevelopmentRelease

count() {
  if ls "$1"/*.xml >/dev/null 2>&1; then
    awk -F'"' '/<testsuite / { for (i = 1; i < NF; i++) { if ($i ~ / tests=$/) t += $(i + 1); if ($i ~ / failures=$/) f += $(i + 1); if ($i ~ / errors=$/) e += $(i + 1) } } END { printf "%d tests, %d failed", t, f + e }' "$1"/*.xml
  else
    printf "not run"
  fi
}
note ""
note "Gradle: passed"
note "  shared Kotlin Multiplatform tests: $(count apps/mobile/shared/build/test-results/jvmTest)"
note "  app unit tests: $(count apps/mobile/android/app/build/test-results/testDevelopmentDebugUnitTest)"
# End-to-end encryption is in the app only if the module's native library is packed into the APK.
apk_files() { if command -v unzip >/dev/null 2>&1; then unzip -Z1 "$1"; else "$JAVA_HOME/bin/jar" tf "$1"; fi; }
for apk in apps/mobile/android/app/build/outputs/apk/development/*/*.apk; do
  apk_files "$apk" > "$TMP/apk-files.txt" 2>/dev/null
  for abi in arm64-v8a x86_64; do
    grep -qx "lib/$abi/libclassroom-mls-native.so" "$TMP/apk-files.txt" \
      || stop "$(basename "$apk") has no lib/$abi/libclassroom-mls-native.so: end-to-end encryption would be off in it."
  done
done
note "  end-to-end encryption library: in both APKs (arm64-v8a, x86_64)"

# -----------------------------------------------------------------------------
# 3. Back into the main Codespace
# -----------------------------------------------------------------------------
mapfile -t apks < <(ls apps/mobile/android/app/build/outputs/apk/development/*/*.apk)
for apk in "${apks[@]}"; do note "  $(basename "$apk")  $(du -h "$apk" | cut -f1)"; done
note ""
note "Free here now: $(free_gb) GB"
note "Done. The APKs and this report are in the main Codespace: $MAIN_PATH/android-apk/"
note "To try app-development-release.apk on your own emulator or phone (Android 7 or newer):"
note "  1. Here in the builder:  bash phone-test.sh"
note "     It opens the main Codespace's server for the app, checks it, and closes it again when you"
note "     press Enter."
note "  2. In the main Codespace's Explorer: android-apk → app-development-release.apk → right click →"
note "     Download. Emulator: drag the file onto its window. Phone: open the file (allow installing"
note "     from this source once)."
# One session again: the commands come first on its input, then the APKs and this report as a
# base64 tar, which the main Codespace unpacks into android-apk/ and lists back.
echo "Copying the APKs and the report into the main Codespace ..."
{
  printf '%s\n' 'set -euo pipefail' \
    'mkdir -p "$1/android-apk" && printf "*\n" > "$1/android-apk/.gitignore"' \
    'base64 -d | tar -xzf - -C "$1/android-apk"; ls -1 "$1/android-apk"; exit 0'
  tar -czf - -C "$(dirname "$REPORT")" "$(basename "$REPORT")" \
    $(for apk in "${apks[@]}"; do printf -- '-C %s %s ' "$PWD/$(dirname "$apk")" "$(basename "$apk")"; done) | base64 -w 76
} | "${GH[@]}" codespace ssh -c "$MAIN" -- bash -s -- "$MAIN_PATH" >"$TMP/back.txt" 2>>"$LOGDIR/remote.log" || true
arrived=yes
for f in "$(basename "$REPORT")" "${apks[@]##*/}"; do
  tr -d '\r' < "$TMP/back.txt" | grep -qx -- "$f" || arrived=no
done
if [ "$arrived" != yes ]; then
  tail -n 10 "$LOGDIR/remote.log" | quote_log
  echo "Copying back failed (see $LOGDIR/remote.log); the APKs are here: $APP_DIR/apps/mobile/android/app/build/outputs/apk/development/" | tee -a "$REPORT"
  exit 1
fi
echo "Copied to the main Codespace: $MAIN_PATH/android-apk/ ($(tr -d '\r' < "$TMP/back.txt" | grep -c .) files there)"
