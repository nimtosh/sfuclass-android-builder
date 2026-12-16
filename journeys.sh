#!/usr/bin/env bash
# =============================================================================
# journeys.sh — the device journeys on a GitHub runner (Classroom Platform v17 · V17-08)
#
# Phone and web together on one fresh server: the main repository's tree runs on a GitHub
# runner (.github/workflows/device-journeys.yml with ci/journeys-run.sh) — server, LiveKit,
# database and web next to an Android emulator — and apps/mobile/e2e/journeys.sh drives both:
# a voice message each way in a plain and in an encrypted chat, an encrypted call with sound and
# picture both ways, an encrypted Zone planned on the phone and seen on the web (and the notice
# without a plan). Two rounds by default: "twice in a row".
#
# This script, in the builder Codespace:
#   1. takes from the main Codespace (over gh codespace ssh; nothing changes there but
#      ~/.classroom-journeys, the journeys' own keys): the two public key-transparency keys
#      (ops/scripts/device-journeys.sh keys) and the working tree with its built native and
#      WebAssembly packages (device-journeys.sh pack)
#   2. builds the journey APK from that tree in /workspaces/classroom-journeys (removed again
#      afterwards; build-apk.sh's /workspaces/classroom-app and its APKs stay as they are):
#      the development release build for http://192.168.77.1 (the runner's journey address)
#   3. packs APK and tree, encrypts them with a new random key (a one-run secret) and uploads
#      them as a release asset; the release and the key are deleted after the run
#   4. starts the workflow and follows it (about an hour)
#   5. brings the report back: /workspaces/device-journeys-report.txt here, and with the
#      screenshots of failed steps into the main Codespace: android-apk/device-journeys-<time>/
#
# The runner: GitHub's standard one, 4 cores and 16 GB while this repository is public, 2 cores
# and 8 GB while it is private; the report says which it was.
#
# Usage (in the builder Codespace's terminal, after bash build-apk.sh once):
#   bash journeys.sh                         two rounds, Android 14 (API 34)
#   bash journeys.sh --rounds 1              one round
#   bash journeys.sh --only call             one journey (voice-plain, voice-encrypted, call,
#                                            zone, zone-no-plan; several with commas)
#   bash journeys.sh --phone-sound report    the phone's sound reported, not required
#   bash journeys.sh --keep-build            keep /workspaces/classroom-journeys
#   bash journeys.sh <codespace-name>        a particular main Codespace
#
# Needs: the workflow and ci/journeys-run.sh pushed to this repository (bash
# v17-builder-journeys.sh does that), the GitHub CLI login of build-apk.sh, and the main
# Codespace with ops/scripts/device-journeys.sh (v17-device-journeys.sh installs it).
# =============================================================================
set -Euo pipefail
export LC_ALL=C

API=34
ROUNDS=2
ONLY=""
PHONE_SOUND=required
KEEP_BUILD=0
MAIN=""
while [ $# -gt 0 ]; do
  case "$1" in
    --api) API="${2:-}"; shift 2 ;;
    --rounds) ROUNDS="${2:-}"; shift 2 ;;
    --only) ONLY="${2:-}"; shift 2 ;;
    --phone-sound) PHONE_SOUND="${2:-}"; shift 2 ;;
    --keep-build) KEEP_BUILD=1; shift ;;
    -h|--help) sed -n '2,41p' "$0"; exit 0 ;;
    -*) echo "Unknown option: $1 (see --help)" >&2; exit 2 ;;
    *) MAIN="$1"; shift ;;
  esac
done
case "$API" in ''|*[!0-9]*) echo "--api takes a number, for example 34." >&2; exit 2 ;; esac
[ "$API" -ge 26 ] || { echo "The journeys need Android 8 (API 26) or newer." >&2; exit 2; }
case "$ROUNDS" in [1-9]) ;; *) echo "--rounds takes 1 to 9." >&2; exit 2 ;; esac
case "$ONLY" in *[!a-z,-]*) echo "--only takes journey names such as call or voice-plain,zone." >&2; exit 2 ;; esac
case "$PHONE_SOUND" in required|report) ;; *) echo "--phone-sound takes required or report." >&2; exit 2 ;; esac

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAIN_REPO="${MAIN_REPO:-nimtosh/sfuclass_08}"
MAIN_PATH="${MAIN_PATH:-/workspaces/sfuclass_08}"
JOURNEY_DIR="/workspaces/classroom-journeys"
JOURNEYS_HOST="192.168.77.1"
STAMP="$(date +%Y%m%d-%H%M%S)"
LOGDIR="/workspaces/device-journeys-logs/$STAMP"
REPORT="/workspaces/device-journeys-report.txt"
mkdir -p "$LOGDIR"
: > "$REPORT"

GH=(env -u GITHUB_TOKEN -u GH_TOKEN gh)
note() { printf '%s\n' "$*" | tee -a "$REPORT"; }
stop() { note ""; note "STOPPED: $*"; note "Report: $REPORT"; exit 1; }
quote_log() { sed -E 's/(KEY|SECRET|TOKEN|PASSWORD)([A-Z_]*)=.*/\1\2=«redacted»/' | sed 's/^/  | /' | tee -a "$REPORT"; }
free_gb() { df -BG --output=avail /workspaces 2>/dev/null | tail -n 1 | tr -dc '0-9'; }
TMP="$(mktemp -d)"
( umask 077; : > "$TMP/.keep" )
TAG=""
RUN_ID=""
REPO=""

cleanup() {
  if [ -n "$RUN_ID" ]; then
    state="$("${GH[@]}" run view "$RUN_ID" -R "$REPO" --json status --jq .status 2>/dev/null || true)"
    if [ -n "$state" ] && [ "$state" != completed ]; then
      "${GH[@]}" run cancel "$RUN_ID" -R "$REPO" >/dev/null 2>&1 && echo "The workflow run was cancelled."
    fi
  fi
  if [ -n "$TAG" ]; then
    "${GH[@]}" release delete "$TAG" -R "$REPO" --cleanup-tag -y >/dev/null 2>&1 || echo "Could not delete the release $TAG (delete it under Releases)."
    "${GH[@]}" secret delete DEVICE_JOURNEYS_KEY -R "$REPO" >/dev/null 2>&1 || true
  fi
  if [ "$KEEP_BUILD" = 0 ] && [ -d "$JOURNEY_DIR" ]; then rm -rf -- "${JOURNEY_DIR:?}"; fi
  rm -rf -- "${TMP:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

note "Classroom device journeys (V17-08) — $STAMP: $ROUNDS round(s), Android API $API${ONLY:+, only $ONLY}, phone sound $PHONE_SOUND"

# -----------------------------------------------------------------------------
# What this needs
# -----------------------------------------------------------------------------
"${GH[@]}" codespace list --limit 1 >/dev/null 2>&1 || stop "the GitHub CLI has no access to your Codespaces: env -u GITHUB_TOKEN gh auth login -h github.com -s codespace -w"
REPO="$(cd "$HERE" && "${GH[@]}" repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null || true)"
[ -n "$REPO" ] || stop "this folder is not the builder repository on GitHub ($HERE)."
"${GH[@]}" workflow view device-journeys.yml -R "$REPO" >/dev/null 2>&1 || stop "the workflow is not on GitHub yet: run bash v17-builder-journeys.sh (it commits and pushes it)."
if [ -n "$(cd "$HERE" && git status --porcelain -- ci/journeys-run.sh .github/workflows/device-journeys.yml 2>/dev/null)" ]; then
  stop "ci/journeys-run.sh or the workflow has changes that are not pushed: the runner would use the pushed version. Run bash v17-builder-journeys.sh again."
fi
ENV_FILE="${CLASSROOM_ANDROID_DIR:-/workspaces/.classroom-android}/env.sh"
[ -f "$ENV_FILE" ] || stop "no Android SDK set up ($ENV_FILE): run bash build-apk.sh once first."
[ "$(free_gb)" -ge 8 ] 2>/dev/null || stop "only $(free_gb) GB free on /workspaces; the journey build needs about 8 GB (it is removed again afterwards)."
note "Builder repository: $REPO; free on /workspaces: $(free_gb) GB"
# GitHub's standard runner has 4 cores and 16 GB for a public repository, 2 cores and 8 GB for a private one.
case "$("${GH[@]}" repo view "$REPO" --json visibility --jq .visibility 2>/dev/null || true)" in
  PUBLIC) note "Runner: public repository, so GitHub's runner with 4 cores and 16 GB." ;;
  PRIVATE|INTERNAL) note "Runner: private repository, so GitHub's runner with 2 cores and 8 GB (the journeys are meant for the 4 cores of a public one)." ;;
  *) note "Runner: the repository's visibility could not be read; its runner has 4 cores if it is public, 2 if private." ;;
esac

if [ -z "$MAIN" ]; then
  mapfile -t found < <("${GH[@]}" codespace list --repo "$MAIN_REPO" --json name --jq '.[].name' 2>/dev/null | grep -v "^${CODESPACE_NAME:-none}$" || true)
  case "${#found[@]}" in
    0) stop "no Codespace of $MAIN_REPO found." ;;
    1) MAIN="${found[0]}" ;;
    *) stop "several Codespaces of $MAIN_REPO: name the one to take the tree from: bash journeys.sh <codespace-name>" ;;
  esac
fi
note "Main Codespace: $MAIN"

# -----------------------------------------------------------------------------
# 1. Keys and tree from the main Codespace
# -----------------------------------------------------------------------------
echo "Packing the main Codespace's tree (device-journeys.sh keys, pack) ..."
"${GH[@]}" codespace ssh -c "$MAIN" -- bash -s -- "$MAIN_PATH" >"$TMP/remote.txt" 2>"$LOGDIR/remote.log" <<'REMOTE' || stop "the main Codespace could not be reached over gh codespace ssh (see $LOGDIR/remote.log)."
set -euo pipefail
cd "$1"
if [ ! -f ops/scripts/device-journeys.sh ]; then echo 'state=no-script'; exit 0; fi
umask 077
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
if ! bash ops/scripts/device-journeys.sh keys > "$work/keys.txt" 2> "$work/keys.err"; then
  echo 'state=keys-failed'; echo '--ERR--'; tail -n 15 "$work/keys.err"; echo '--END--'; exit 0
fi
if ! bash ops/scripts/device-journeys.sh pack "$work/tree.tgz" > "$work/pack.txt" 2>&1; then
  echo 'state=pack-failed'; echo '--ERR--'; tail -n 15 "$work/pack.txt"; echo '--END--'; exit 0
fi
echo 'state=ok'
printf 'commit=%s\n' "$(git rev-parse --short HEAD)"
printf 'subject=%s\n' "$(git log -1 --format=%s | tr -d '\n' | cut -c1-120)"
printf 'uncommitted=%s\n' "$(git status --porcelain | wc -l | tr -d ' ')"
cat "$work/pack.txt"
echo '--KEYS--'; cat "$work/keys.txt"
echo '--TREE--'; base64 -w 76 "$work/tree.tgz"
echo '--END--'
REMOTE
tr -d '\r' < "$TMP/remote.txt" > "$TMP/remote.clean"
rm -f "$TMP/remote.txt"
case "$(sed -n 's/^state=//p' "$TMP/remote.clean" | head -n 1)" in
  ok) ;;
  no-script) stop "the main Codespace has no ops/scripts/device-journeys.sh: run v17-device-journeys.sh there first." ;;
  keys-failed|pack-failed)
    note "What the main Codespace said:"
    sed -n '/^--ERR--$/,/^--END--$/p' "$TMP/remote.clean" | sed '1d;$d' | quote_log
    stop "device-journeys.sh $(sed -n 's/^state=\(.*\)-failed$/\1/p' "$TMP/remote.clean") failed in the main Codespace." ;;
  *) stop "the main Codespace did not answer as expected (see $LOGDIR/remote.log)." ;;
esac
grep -qx -- '--END--' "$TMP/remote.clean" || stop "the answer of the main Codespace was cut off; run this again."
COMMIT="$(sed -n 's/^commit=//p' "$TMP/remote.clean")"
note "Source: commit $COMMIT — $(sed -n 's/^subject=//p' "$TMP/remote.clean"); $(sed -n 's/^uncommitted=//p' "$TMP/remote.clean") uncommitted change(s) included; $(sed -n 's/^files=//p' "$TMP/remote.clean") files, packed $(sed -n 's/^size=//p' "$TMP/remote.clean")"
want_sha="$(sed -n 's/^sha=//p' "$TMP/remote.clean")"
sed -n '/^--KEYS--$/,/^--TREE--$/p' "$TMP/remote.clean" | sed '1d;$d' > "$TMP/keys.txt"
sed -n '/^--TREE--$/,/^--END--$/p' "$TMP/remote.clean" | sed '1d;$d' | base64 -d > "$TMP/tree.tgz"
rm -f "$TMP/remote.clean"
[ "$(sha256sum "$TMP/tree.tgz" | cut -d' ' -f1)" = "$want_sha" ] || stop "the packed tree arrived damaged (checksum differs); run it again."
KT_ROOT="$(sed -n 's/^KT_ROOT_PUBLIC_KEY=//p' "$TMP/keys.txt")"
KT_VRF="$(sed -n 's/^KT_VRF_PUBLIC_KEY=//p' "$TMP/keys.txt")"
[ -n "$KT_ROOT" ] && [ -n "$KT_VRF" ] || stop "the main Codespace gave no key-transparency keys."
note "Key-transparency keys of the journeys: 2 of 2 (the journeys' own, not the main server's)."

# -----------------------------------------------------------------------------
# 2. The journey APK
# -----------------------------------------------------------------------------
rm -rf -- "${JOURNEY_DIR:?}"
mkdir -p "$JOURNEY_DIR"
tar -xzf "$TMP/tree.tgz" -C "$JOURNEY_DIR" || stop "the packed tree could not be unpacked."
cd "$JOURNEY_DIR" || stop "cannot enter $JOURNEY_DIR."
[ -d apps/mobile/android ] && [ -f apps/mobile/e2e/journeys.sh ] || stop "the packed tree has no apps/mobile/android or apps/mobile/e2e/journeys.sh (run v17-device-journeys.sh in the main Codespace)."

echo "npm install ..."
if ! { npm ci --no-audit --no-fund --ignore-scripts && npm run postinstall --if-present -w @classroom/mobile; } >"$LOGDIR/npm.log" 2>&1; then
  tail -n 25 "$LOGDIR/npm.log" | quote_log
  stop "npm install failed (see $LOGDIR/npm.log)."
fi
set +u
# shellcheck disable=SC1090
. "$ENV_FILE"
set -u
note "npm install: done; Android SDK: $ANDROID_HOME"

# The encryption library, as build-apk.sh builds it (and from the same cache when mls-core is unchanged).
MLS_MODULE="apps/mobile/modules/mls-native"
TOOLS_DIR="${CLASSROOM_ANDROID_DIR:-/workspaces/.classroom-android}"
export RUSTUP_HOME="$TOOLS_DIR/rustup" CARGO_HOME="$TOOLS_DIR/cargo" CARGO_TARGET_DIR="$TOOLS_DIR/cargo-target"
export PATH="$CARGO_HOME/bin:$PATH"
command -v cargo >/dev/null 2>&1 || stop "no Rust toolchain in $TOOLS_DIR: run bash build-apk.sh once first."
MLS_KEY="$( { find packages/mls-core "$MLS_MODULE" -type f \
    ! -path '*/target/*' ! -path '*/jniLibs/*' ! -path '*/node_modules/*' ! -path '*/android/build/*' ! -path '*/.cxx/*' -print0 \
    | sort -z | xargs -0 sha256sum; rustc --version 2>/dev/null; } | sha256sum | cut -c1-16)"
MLS_CACHE="$TOOLS_DIR/mls-native-cache/$MLS_KEY.tgz"
if [ -f "$MLS_CACHE" ]; then
  tar -xzf "$MLS_CACHE" -C "$MLS_MODULE"
  note "Encryption library: reused (mls-core unchanged since the last build)."
else
  echo "Encryption library: building packages/mls-core for Android (15–30 minutes) ..."
  NDK_DIR="$(ls -1d "$ANDROID_HOME"/ndk/* 2>/dev/null | sort -V | tail -n 1)"
  [ -n "$NDK_DIR" ] || stop "no Android NDK in $ANDROID_HOME/ndk."
  if ! (cd apps/mobile && ANDROID_NDK_HOME="$NDK_DIR" npm run build:native:android) >"$LOGDIR/mls-native.log" 2>&1; then
    { grep -E '^error|error\[|error:|failed' "$LOGDIR/mls-native.log" | head -n 30; tail -n 15 "$LOGDIR/mls-native.log"; } | quote_log
    stop "the encryption library could not be built (see $LOGDIR/mls-native.log)."
  fi
  mkdir -p "$(dirname "$MLS_CACHE")"
  tar -czf "$MLS_CACHE" -C "$MLS_MODULE" android/src/main/jniLibs cpp src
  note "Encryption library: built."
fi

echo "Gradle: the journey APK (development release for http://$JOURNEYS_HOST; 10–30 minutes) ..."
if ! (cd apps/mobile/android && env API_URL="http://$JOURNEYS_HOST:4000" WEB_URL="http://$JOURNEYS_HOST:5173" \
    KT_ROOT_PUBLIC_KEY="$KT_ROOT" KT_VRF_PUBLIC_KEY="$KT_VRF" \
    ./gradlew --no-daemon -Pclassroom.debugSignedRelease=true :app:assembleDevelopmentRelease) >"$LOGDIR/gradle.log" 2>&1; then
  note "FAILED: the journey APK. What Gradle reported:"
  { grep -E '^e: |error:|What went wrong|^> (A failure|Could not|Failed)|^\* What' "$LOGDIR/gradle.log" | grep -v '^> Task ' | head -n 40; tail -n 10 "$LOGDIR/gradle.log"; } | quote_log
  stop "the journey APK could not be built (see $LOGDIR/gradle.log)."
fi
APK="apps/mobile/android/app/build/outputs/apk/development/release/app-development-release.apk"
[ -f "$APK" ] || stop "Gradle finished without $APK."
apk_files() { if command -v unzip >/dev/null 2>&1; then unzip -Z1 "$1"; else "$JAVA_HOME/bin/jar" tf "$1"; fi; }
apk_files "$APK" > "$TMP/apk-files.txt" 2>/dev/null
grep -qx "lib/x86_64/libclassroom-mls-native.so" "$TMP/apk-files.txt" || stop "the journey APK has no lib/x86_64/libclassroom-mls-native.so: end-to-end encryption would be off on the emulator."
note "Journey APK: $(du -h "$APK" | cut -f1), server http://$JOURNEYS_HOST:4000, end-to-end encryption library in it."

# -----------------------------------------------------------------------------
# 3. The encrypted bundle
# -----------------------------------------------------------------------------
mkdir -p "$TMP/bundle/apks"
cp "$APK" "$TMP/bundle/apks/journey.apk"
mv "$TMP/tree.tgz" "$TMP/bundle/tree.tgz"
printf 'BUNDLE_STAMP=%q\nCOMMIT=%q\nJOURNEYS_HOST=%q\nTREE_SHA=%q\nKT_ROOT_PUBLIC_KEY=%q\nKT_VRF_PUBLIC_KEY=%q\n' \
  "$STAMP" "$COMMIT" "$JOURNEYS_HOST" "$want_sha" "$KT_ROOT" "$KT_VRF" > "$TMP/bundle/meta.env"
cd "$HERE" || stop "cannot return to $HERE."
if [ "$KEEP_BUILD" = 0 ]; then rm -rf -- "${JOURNEY_DIR:?}"; fi
tar -C "$TMP/bundle" -czf "$TMP/bundle.tgz" .
rm -rf -- "${TMP:?}/bundle"
( umask 077; openssl rand -base64 48 | tr -d '\n' > "$TMP/key" )
openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -pass "file:$TMP/key" -in "$TMP/bundle.tgz" -out "$TMP/bundle.tgz.enc" || stop "the bundle could not be encrypted."
"${GH[@]}" secret set DEVICE_JOURNEYS_KEY -R "$REPO" < "$TMP/key" >/dev/null 2>>"$LOGDIR/secrets.log" || stop "the one-run key could not be set as a secret."
rm -f "$TMP/key" "$TMP/bundle.tgz"
TAG="device-journeys-$STAMP"
echo "Uploading the encrypted bundle ($(du -h "$TMP/bundle.tgz.enc" | cut -f1)) ..."
"${GH[@]}" release create "$TAG" "$TMP/bundle.tgz.enc" -R "$REPO" --prerelease \
  --title "Device journeys $STAMP (encrypted, deleted after the run)" \
  --notes "Encrypted bundle of one journeys.sh run; deleted when the run ends." >/dev/null 2>"$LOGDIR/release.log" \
  || { TAG=""; stop "the release could not be created (see $LOGDIR/release.log)."; }
rm -f "$TMP/bundle.tgz.enc"

# -----------------------------------------------------------------------------
# 4. The workflow
# -----------------------------------------------------------------------------
echo "Starting the workflow ..."
started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
"${GH[@]}" workflow run device-journeys.yml -R "$REPO" -f tag="$TAG" -f api="$API" -f rounds="$ROUNDS" -f only="$ONLY" -f phone_sound="$PHONE_SOUND" \
  >>"$LOGDIR/workflow.log" 2>&1 || stop "the workflow could not be started (see $LOGDIR/workflow.log)."
for _ in $(seq 1 30); do
  RUN_ID="$("${GH[@]}" run list -R "$REPO" --workflow device-journeys.yml --event workflow_dispatch --limit 10 --json databaseId,createdAt --jq "[.[] | select(.createdAt >= \"$started\")] | last | .databaseId // empty" 2>/dev/null || true)"
  [ -n "$RUN_ID" ] && break
  sleep 4
done
[ -n "$RUN_ID" ] || stop "the workflow run did not appear (see the Actions tab of $REPO)."
note "Workflow run: https://github.com/$REPO/actions/runs/$RUN_ID (about an hour)"
"${GH[@]}" run watch "$RUN_ID" -R "$REPO" --interval 60 --exit-status >"$LOGDIR/watch.log" 2>&1
conclusion="$("${GH[@]}" run view "$RUN_ID" -R "$REPO" --json conclusion --jq .conclusion 2>/dev/null || echo unknown)"

# -----------------------------------------------------------------------------
# 5. The report
# -----------------------------------------------------------------------------
mkdir -p "$TMP/result"
if "${GH[@]}" run download "$RUN_ID" -R "$REPO" -n device-journeys-report -D "$TMP/result" >>"$LOGDIR/workflow.log" 2>&1 && [ -f "$TMP/result/report.txt" ]; then
  note ""
  sed 's/^/  /' "$TMP/result/report.txt" | tee -a "$REPORT"
  cp -r "$TMP/result" "$LOGDIR/result"
else
  note ""
  note "No report came back from the runner; its log: gh run view $RUN_ID -R $REPO --log-failed"
fi
note ""
note "Workflow: $conclusion — https://github.com/$REPO/actions/runs/$RUN_ID"

mkdir -p "$TMP/pack"
cp "$REPORT" "$TMP/pack/"
if [ -d "$TMP/result" ]; then
  (cd "$TMP/result" && find . -type f \( -name '*.png' -o -name 'after-failure.txt' -o -name 'journeys-report.txt' \) -exec cp --parents {} "$TMP/pack/" \;) 2>/dev/null
fi
DEST="android-apk/device-journeys-$STAMP"
echo "Copying the report into the main Codespace ..."
{
  printf '%s\n' 'set -euo pipefail' \
    'mkdir -p "$1/android-apk" && printf "*\n" > "$1/android-apk/.gitignore"' \
    'mkdir -p "$1/$2" && base64 -d | tar -xzf - -C "$1/$2"; echo copied-ok; exit 0'
  tar -czf - -C "$TMP/pack" . | base64 -w 76
} | "${GH[@]}" codespace ssh -c "$MAIN" -- bash -s -- "$MAIN_PATH" "$DEST" >"$TMP/back.txt" 2>>"$LOGDIR/remote.log" || true
if tr -d '\r' < "$TMP/back.txt" | grep -qx copied-ok; then echo "In the main Codespace: $MAIN_PATH/$DEST/"; else echo "Copying back failed; the report is here: $REPORT"; fi
[ "$conclusion" = success ] && echo "Device journeys: passed." || { echo "Device journeys: something failed (see above)."; exit 1; }
