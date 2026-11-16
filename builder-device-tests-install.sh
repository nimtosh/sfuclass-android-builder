#!/usr/bin/env bash
# =============================================================================
# builder-device-tests-install.sh — the builder repository's device tests on
# GitHub Actions (Classroom Platform v12.1 · V12-22)
#
# Run in the builder Codespace, in the folder with build-apk.sh. It writes:
#   device-tests.sh                       starts and follows a run (replaces the emulator-in-
#                                         Codespace version: Codespaces have no /dev/kvm)
#   ci/device-tests-run.sh                what the GitHub runner does: emulator, flows, report
#   .github/workflows/device-tests.yml    the workflow (started only by device-tests.sh)
#   device-tests-diagnose.sh              why flows failed: steps, messages, the sign-in probe
# then commits them and pushes them (this repository holds no secrets; the
# workflow must be on GitHub to be started). A workflow file can only be pushed
# with the "workflow" permission: if it is missing, the script says the one
# command that adds it, then run this again.
#
# Usage:  bash builder-device-tests-install.sh
# =============================================================================
set -Eeuo pipefail
export LC_ALL=C
cd "$(dirname "${BASH_SOURCE[0]}")"
[ -f build-apk.sh ] || { echo "Run this in the builder repository (the folder with build-apk.sh)." >&2; exit 2; }
[ ! -d apps/mobile ] || { echo "This is the main repository; run it in the builder Codespace." >&2; exit 2; }
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "This folder is not a git repository." >&2; exit 2; }
GH=(env -u GITHUB_TOKEN -u GH_TOKEN gh)
STAMP="$(date +%Y%m%d-%H%M%S)"
sha() { sha256sum "$1" | cut -d' ' -f1; }

# device-tests.sh: the delivered emulator-in-Codespace version (or any earlier one) is replaced;
# it is kept as device-tests.sh.before-<time> when it is not the delivered one.
PREV_DEVICE_TESTS="cfeb4c2d6584f76cd15a521d91fddee051ce72e8ffa7c48712bacc21dda1a1b6"

write_0() {
  mkdir -p "$(dirname 'device-tests.sh')"
  cat > 'device-tests.sh.new' <<'BINST_EOF_0'
#!/usr/bin/env bash
# =============================================================================
# device-tests.sh — Android device tests on a GitHub runner (Classroom Platform
# v12.1 · V12-22)
#
# Codespaces have no hardware virtualisation, so the emulator runs on a GitHub
# Actions runner of this repository (.github/workflows/device-tests.yml with
# ci/device-tests-run.sh). Run after bash build-apk.sh; this script:
#
#   1. builds the two extra APKs the tests need in /workspaces/classroom-app:
#      the debug build's instrumented tests and the preview build (a second
#      installation for the expired-session flow)
#   2. reads the test data from the main Codespace's apps/mobile/e2e/.env and
#      sets it as this repository's Actions secrets (values never shown)
#   3. packs the APKs and the Maestro flows, encrypts them with a new random
#      key (a one-run secret) and uploads them as a release asset — so even in
#      a public repository nobody else can read them; the release and the key
#      are deleted after the run
#   4. makes sure the main Codespace's server answers (--open-ports makes ports
#      4000 and 5173 public for the run and puts them back afterwards), starts
#      the workflow, follows it, and keeps the main Codespace awake meanwhile
#   5. brings the report back: /workspaces/device-tests-report.txt here, and
#      with the screenshots of failed flows into the main Codespace:
#      android-apk/device-tests-<time>/
#
# Usage (in the builder Codespace's terminal):
#   bash device-tests.sh --open-ports              every cell, Android 14 (API 34)
#   bash device-tests.sh --open-ports --api 29     another Android version (another matrix cell)
#   bash device-tests.sh --open-ports --only offline-message   one flow on the release build
#   bash device-tests.sh --open-ports <codespace-name>         a particular main Codespace
#
# Needs: the workflow and ci/ pushed to this repository (bash builder-device-tests-install.sh
# does that), and the GitHub CLI login of build-apk.sh.
# =============================================================================
set -Euo pipefail
export LC_ALL=C

API=34
ONLY=""
OPEN_PORTS=0
MAIN=""
while [ $# -gt 0 ]; do
  case "$1" in
    --api) API="${2:-}"; shift 2 ;;
    --only) ONLY="${2:-}"; shift 2 ;;
    --open-ports) OPEN_PORTS=1; shift ;;
    -h|--help) sed -n '2,36p' "$0"; exit 0 ;;
    -*) echo "Unknown option: $1 (see --help)" >&2; exit 2 ;;
    *) MAIN="$1"; shift ;;
  esac
done
case "$API" in ''|*[!0-9]*) echo "--api takes a number, for example 34." >&2; exit 2 ;; esac
[ "$API" -ge 24 ] || { echo "The app needs Android 7 (API 24) or newer." >&2; exit 2; }
case "$ONLY" in *[!a-z-]*) echo "--only takes a flow name such as offline-message." >&2; exit 2 ;; esac

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAIN_REPO="${MAIN_REPO:-Goldenboypy/sfuclass_07}"
MAIN_PATH="${MAIN_PATH:-/workspaces/sfuclass_07}"
APP_DIR="/workspaces/classroom-app"
STAMP="$(date +%Y%m%d-%H%M%S)"
LOGDIR="/workspaces/device-tests-logs/$STAMP"
REPORT="/workspaces/device-tests-report.txt"
mkdir -p "$LOGDIR"
: > "$REPORT"

GH=(env -u GITHUB_TOKEN -u GH_TOKEN gh)
note() { printf '%s\n' "$*" | tee -a "$REPORT"; }
stop() { note ""; note "STOPPED: $*"; note "Report: $REPORT"; exit 1; }
TMP="$(mktemp -d)"
( umask 077; : > "$TMP/.keep" )
PORTS_TO_RESTORE=()
TAG=""
RUN_ID=""
KEEPALIVE_PID=""
REPO=""

cleanup() {
  [ -n "$KEEPALIVE_PID" ] && kill "$KEEPALIVE_PID" 2>/dev/null
  if [ -n "$RUN_ID" ]; then
    state="$("${GH[@]}" run view "$RUN_ID" -R "$REPO" --json status --jq .status 2>/dev/null || true)"
    if [ -n "$state" ] && [ "$state" != completed ]; then
      "${GH[@]}" run cancel "$RUN_ID" -R "$REPO" >/dev/null 2>&1 && echo "The workflow run was cancelled."
    fi
  fi
  if [ -n "$TAG" ]; then
    "${GH[@]}" release delete "$TAG" -R "$REPO" --cleanup-tag -y >/dev/null 2>&1 || echo "Could not delete the release $TAG (delete it under Releases)."
    "${GH[@]}" secret delete DEVICE_TESTS_KEY -R "$REPO" >/dev/null 2>&1 || true
  fi
  if [ "${#PORTS_TO_RESTORE[@]}" -gt 0 ]; then
    if "${GH[@]}" codespace ports visibility "${PORTS_TO_RESTORE[@]}" -c "$MAIN" >/dev/null 2>&1; then
      echo "Ports of the main Codespace back as they were: ${PORTS_TO_RESTORE[*]}"
    else
      echo "Could not put the ports back (${PORTS_TO_RESTORE[*]}): set them in the main Codespace's Ports tab."
    fi
  fi
  rm -rf -- "${TMP:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

note "Classroom device tests (V12-22) — $STAMP"

# -----------------------------------------------------------------------------
# What this needs
# -----------------------------------------------------------------------------
APK_DIR="$APP_DIR/apps/mobile/android/app/build/outputs/apk"
RELEASE_APK="$APK_DIR/development/release/app-development-release.apk"
DEBUG_APK="$APK_DIR/development/debug/app-development-debug.apk"
[ -f "$RELEASE_APK" ] && [ -f "$DEBUG_APK" ] || stop "no APKs from build-apk.sh here: run bash build-apk.sh first."
grep -q 'E2E-RESULT' "$APP_DIR/apps/mobile/e2e/run.sh" 2>/dev/null || stop "the e2e runner in $APP_DIR is older than V12-22: install mobile-v12-22 in the main Codespace, then bash build-apk.sh."
note "APKs from build-apk.sh: $(date -r "$RELEASE_APK" '+%Y-%m-%d %H:%M')"

"${GH[@]}" codespace list --limit 1 >/dev/null 2>&1 || stop "the GitHub CLI has no access to your Codespaces: env -u GITHUB_TOKEN gh auth login -h github.com -s codespace -w"
REPO="$(cd "$HERE" && "${GH[@]}" repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null || true)"
[ -n "$REPO" ] || stop "this folder is not the builder repository on GitHub ($HERE)."
"${GH[@]}" workflow view device-tests.yml -R "$REPO" >/dev/null 2>&1 || stop "the workflow is not on GitHub yet: run bash builder-device-tests-install.sh (it commits and pushes it)."
if [ -n "$(cd "$HERE" && git status --porcelain -- ci .github 2>/dev/null)" ]; then
  stop "ci/ or .github/ has changes that are not pushed: the runner would use the pushed version. Run bash builder-device-tests-install.sh again."
fi
note "Builder repository: $REPO ($("${GH[@]}" repo view "$REPO" --json visibility --jq .visibility 2>/dev/null | tr 'A-Z' 'a-z'))."

if [ -z "$MAIN" ]; then
  mapfile -t found < <("${GH[@]}" codespace list --repo "$MAIN_REPO" --json name --jq '.[].name' 2>/dev/null | grep -v "^${CODESPACE_NAME:-none}$" || true)
  case "${#found[@]}" in
    0) stop "no Codespace of $MAIN_REPO found." ;;
    1) MAIN="${found[0]}" ;;
    *) stop "several Codespaces of $MAIN_REPO: name the one to test against: bash device-tests.sh --open-ports <codespace-name>" ;;
  esac
fi
note "Main Codespace: $MAIN"

# The server's port, checked before the long steps: the API listens on 4000 (the web on 5173 is
# not needed by the device tests).
ports_of_main() {
  "${GH[@]}" codespace ports -c "$MAIN" --json sourcePort,visibility --jq '.[] | "\(.sourcePort):\(.visibility)"' > "$TMP/ports.txt" 2>>"$LOGDIR/remote.log"
}
if ports_of_main; then
  if ! grep -q '^4000:' "$TMP/ports.txt"; then
    note ""
    note "Port 4000 is not forwarded in the main Codespace: its server is not running (it listens on 4000)."
    note "Start the server there, then run this again."
    stop "the server's port 4000 is not forwarded."
  fi
  note "Main Codespace ports: $(tr '\n' ' ' < "$TMP/ports.txt")"
fi

# -----------------------------------------------------------------------------
# 1. The extra APKs
# -----------------------------------------------------------------------------
ENV_FILE="${CLASSROOM_ANDROID_DIR:-/workspaces/.classroom-android}/env.sh"
[ -f "$ENV_FILE" ] || stop "no Android SDK set up ($ENV_FILE): run bash build-apk.sh first."
set +u
# shellcheck disable=SC1090
. "$ENV_FILE"
set -u
DOMAIN="${GITHUB_CODESPACES_PORT_FORWARDING_DOMAIN:-app.github.dev}"
export API_URL="${API_URL:-https://${MAIN}-4000.${DOMAIN}}"
export WEB_URL="${WEB_URL:-https://${MAIN}-5173.${DOMAIN}}"
if [ -z "$ONLY" ]; then
  echo "Gradle: the debug build's instrumented tests and the preview build (5–10 minutes) ..."
  if ! (cd "$APP_DIR/apps/mobile/android" && ./gradlew --no-daemon -Pclassroom.debugSignedRelease=true :app:assembleDevelopmentDebugAndroidTest :app:assemblePreviewRelease) >"$LOGDIR/gradle.log" 2>&1; then
    { grep -E '^e: |error:|What went wrong' "$LOGDIR/gradle.log" | grep -v '^> Task ' | head -n 30; tail -n 10 "$LOGDIR/gradle.log"; } | sed 's/^/  | /' | tee -a "$REPORT"
    stop "the extra APKs could not be built (see $LOGDIR/gradle.log)."
  fi
fi
TEST_APK="$(ls "$APK_DIR"/androidTest/development/debug/*.apk 2>/dev/null | head -n 1)"
PREVIEW_APK="$APK_DIR/preview/release/app-preview-release.apk"

# -----------------------------------------------------------------------------
# 2. The test data → Actions secrets (names only in the report)
# -----------------------------------------------------------------------------
echo "Reading the test data from the main Codespace ..."
"${GH[@]}" codespace ssh -c "$MAIN" -- bash -s -- "$MAIN_PATH" >"$TMP/e2e.txt" 2>"$LOGDIR/remote.log" <<'REMOTE' || stop "the main Codespace could not be reached over gh codespace ssh (see $LOGDIR/remote.log)."
set -euo pipefail
cd "$1"
echo '--ENV--'
f=apps/mobile/e2e/.env
if [ -f "$f" ]; then grep -E '^[[:space:]]*(export[[:space:]]+)?E2E_[A-Z_]+=' "$f" | base64 -w 76; fi
echo '--END--'
REMOTE
tr -d '\r' < "$TMP/e2e.txt" | sed -n '/^--ENV--$/,/^--END--$/p' | sed '1d;$d' | base64 -d > "$TMP/e2e.env" 2>/dev/null
rm -f "$TMP/e2e.txt"
# NAME=value, read literally (as e2e/run.sh reads it); optional quotes around a value go.
value_of() {
  local name="$1" line value
  line="$(grep -E "^[[:space:]]*(export[[:space:]]+)?$name=" "$TMP/e2e.env" | tail -n 1)" || return 1
  value="${line#*=}"
  value="${value%$'\r'}"
  if [[ "$value" == \"*\" && ${#value} -ge 2 ]]; then value="${value:1:${#value}-2}"
  elif [[ "$value" == \'*\' && ${#value} -ge 2 ]]; then value="${value:1:${#value}-2}"; fi
  [ -n "$value" ] || return 1
  printf '%s' "$value"
}
missing=()
for name in E2E_EMAIL E2E_PASSWORD; do
  value_of "$name" >/dev/null || missing+=("$name")
done
if [ "${#missing[@]}" -gt 0 ]; then
  note ""
  note "The main Codespace's apps/mobile/e2e/.env lacks ${missing[*]} (the test account every flow signs in with)."
  note "There, once:  bash apps/mobile/e2e/setup-test-data.sh"
  note "It asks for each value and says what it is for; only the account is required, flows whose"
  note "other data is missing are skipped. Use test accounts."
  stop "test data incomplete."
fi
echo "Setting the test data as Actions secrets of $REPO ..."
set_names=()
for name in E2E_EMAIL E2E_PASSWORD E2E_PEER E2E_PEER_EMAIL E2E_SPACE E2E_SPACE_ID E2E_ZONE_CODE E2E_PERSONA E2E_PERSONA_DEFAULT E2E_LINK_ORIGIN; do
  if value_of "$name" > "$TMP/value" 2>/dev/null; then
    "${GH[@]}" secret set "$name" -R "$REPO" < "$TMP/value" >/dev/null 2>>"$LOGDIR/secrets.log" || stop "the secret $name could not be set (see $LOGDIR/secrets.log)."
    set_names+=("$name")
  else
    # Not in e2e/.env any more: an older value must not stay behind.
    "${GH[@]}" secret delete "$name" -R "$REPO" >/dev/null 2>&1 || true
  fi
done
rm -f "$TMP/value" "$TMP/e2e.env"
note "Test data: ${set_names[*]} set as Actions secrets of $REPO (values not shown); flows needing the others are skipped."

# -----------------------------------------------------------------------------
# 3. The encrypted bundle
# -----------------------------------------------------------------------------
mkdir -p "$TMP/bundle/apks"
cp "$RELEASE_APK" "$TMP/bundle/apks/development-release.apk"
if [ -z "$ONLY" ]; then
  [ -f "$PREVIEW_APK" ] && [ -n "$TEST_APK" ] || stop "the preview APK or the instrumented-test APK is missing after the Gradle build."
  cp "$DEBUG_APK" "$TMP/bundle/apks/development-debug.apk"
  cp "$TEST_APK" "$TMP/bundle/apks/development-debug-androidTest.apk"
  cp "$PREVIEW_APK" "$TMP/bundle/apks/preview-release.apk"
fi
tar -C "$APP_DIR/apps/mobile" --exclude='e2e/.env' --exclude='e2e/.output' -cf - e2e | tar -C "$TMP/bundle" -xf -
printf 'BUNDLE_STAMP=%q\nAPI_URL=%q\n' "$STAMP" "$API_URL" > "$TMP/bundle/meta.env"
tar -C "$TMP/bundle" -czf "$TMP/bundle.tgz" .
( umask 077; openssl rand -base64 48 | tr -d '\n' > "$TMP/key" )
openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -pass file:"$TMP/key" -in "$TMP/bundle.tgz" -out "$TMP/bundle.tgz.enc" || stop "the bundle could not be encrypted."
"${GH[@]}" secret set DEVICE_TESTS_KEY -R "$REPO" < "$TMP/key" >/dev/null 2>>"$LOGDIR/secrets.log" || stop "the one-run key could not be set as a secret."
rm -f "$TMP/key" "$TMP/bundle.tgz"
TAG="device-tests-$STAMP"
echo "Uploading the encrypted bundle ($(du -h "$TMP/bundle.tgz.enc" | cut -f1)) ..."
"${GH[@]}" release create "$TAG" "$TMP/bundle.tgz.enc" -R "$REPO" --prerelease \
  --title "Device tests $STAMP (encrypted, deleted after the run)" \
  --notes "Encrypted test bundle of one device-tests.sh run; deleted when the run ends." >/dev/null 2>"$LOGDIR/release.log" \
  || { TAG=""; stop "the release could not be created (see $LOGDIR/release.log)."; }

# -----------------------------------------------------------------------------
# 4. The server, the workflow
# -----------------------------------------------------------------------------
health() { curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$API_URL/healthz" 2>/dev/null || true; }
code="$(health)"
if [ "$code" != 200 ] && [ "$OPEN_PORTS" = 1 ]; then
  ports_of_main || true
  # 4000 (the API) always; 5173 (the web) only when it is forwarded — a port that is not there
  # makes GitHub refuse the whole change.
  to_open=()
  for port in 4000 5173; do
    was="$(sed -n "s/^$port://p" "$TMP/ports.txt" | head -n 1)"
    [ "$port" = 4000 ] || [ -n "$was" ] || continue
    [ "$was" = public ] && continue
    to_open+=("$port:public")
    [ -n "$was" ] && PORTS_TO_RESTORE+=("$port:$was")
  done
  if [ "${#to_open[@]}" -gt 0 ]; then
    echo "Making ${to_open[*]%%:*} of the main Codespace public for this run ..."
    if ! "${GH[@]}" codespace ports visibility "${to_open[@]}" -c "$MAIN" >"$TMP/visibility.txt" 2>&1; then
      cat "$TMP/visibility.txt" >> "$LOGDIR/remote.log"
      note ""
      note "GitHub refused to change the port visibility:"
      tail -n 5 "$TMP/visibility.txt" | sed 's/^/  | /' | tee -a "$REPORT"
      PORTS_TO_RESTORE=()
      stop "make port 4000 public in the main Codespace's Ports tab (right click → Port Visibility → Public), then run this again without --open-ports."
    fi
    note "Public for this run: ${to_open[*]%%:*}${PORTS_TO_RESTORE[*]:+ (put back afterwards: ${PORTS_TO_RESTORE[*]})}."
  fi
  for _ in 1 2 3 4 5 6; do code="$(health)"; [ "$code" = 200 ] && break; sleep 5; done
fi
if [ "$code" != 200 ]; then
  note ""
  note "The server is not reachable at $API_URL/healthz (HTTP ${code:-none})."
  note "In the main Codespace: start the server and make port 4000 public, or run this script with"
  note "--open-ports, which does that for the run and puts it back afterwards."
  stop "server not reachable."
fi
note "Server: $API_URL answers /healthz."

# Keeps the main Codespace from stopping for inactivity while the runner uses its server.
( while true; do "${GH[@]}" codespace ssh -c "$MAIN" -- true >/dev/null 2>&1; sleep 240; done ) &
KEEPALIVE_PID=$!

echo "Starting the workflow ..."
started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
"${GH[@]}" workflow run device-tests.yml -R "$REPO" -f tag="$TAG" -f api="$API" -f only="$ONLY" >>"$LOGDIR/workflow.log" 2>&1 || stop "the workflow could not be started (see $LOGDIR/workflow.log)."
for _ in $(seq 1 30); do
  RUN_ID="$("${GH[@]}" run list -R "$REPO" --workflow device-tests.yml --event workflow_dispatch --limit 10 --json databaseId,createdAt --jq "[.[] | select(.createdAt >= \"$started\")] | last | .databaseId // empty" 2>/dev/null || true)"
  [ -n "$RUN_ID" ] && break
  sleep 4
done
[ -n "$RUN_ID" ] || stop "the workflow run did not appear (see the Actions tab of $REPO)."
note "Workflow run: https://github.com/$REPO/actions/runs/$RUN_ID (an hour or more for every cell)"
"${GH[@]}" run watch "$RUN_ID" -R "$REPO" --interval 60 --exit-status >"$LOGDIR/watch.log" 2>&1
conclusion="$("${GH[@]}" run view "$RUN_ID" -R "$REPO" --json conclusion --jq .conclusion 2>/dev/null || echo unknown)"

# -----------------------------------------------------------------------------
# 5. The report
# -----------------------------------------------------------------------------
mkdir -p "$TMP/result"
if "${GH[@]}" run download "$RUN_ID" -R "$REPO" -n device-tests-report -D "$TMP/result" >>"$LOGDIR/workflow.log" 2>&1 && [ -f "$TMP/result/report.txt" ]; then
  note ""
  sed 's/^/  /' "$TMP/result/report.txt" | tee -a "$REPORT"
  cp -r "$TMP/result" "$LOGDIR/result"
else
  note ""
  note "No report came back from the runner; its log: gh run view $RUN_ID -R $REPO --log-failed"
  "${GH[@]}" run view "$RUN_ID" -R "$REPO" --log-failed 2>/dev/null | tail -n 30 | grep -Ev 'E2E_PASSWORD|E2E_EMAIL' | sed 's/^/  | /' | tee -a "$REPORT"
fi
note ""
note "Workflow: $conclusion — https://github.com/$REPO/actions/runs/$RUN_ID"

mkdir -p "$TMP/pack"
cp "$REPORT" "$TMP/pack/"
[ -d "$TMP/result" ] && (cd "$TMP/result" && find . -type f -name '*.png' -exec cp --parents {} "$TMP/pack/" \;) 2>/dev/null
DEST="android-apk/device-tests-$STAMP"
echo "Copying the report into the main Codespace ..."
{
  printf '%s\n' 'set -euo pipefail' \
    'mkdir -p "$1/android-apk" && printf "*\n" > "$1/android-apk/.gitignore"' \
    'mkdir -p "$1/$2" && base64 -d | tar -xzf - -C "$1/$2"; echo copied-ok; exit 0'
  tar -czf - -C "$TMP/pack" . | base64 -w 76
} | "${GH[@]}" codespace ssh -c "$MAIN" -- bash -s -- "$MAIN_PATH" "$DEST" >"$TMP/back.txt" 2>>"$LOGDIR/remote.log" || true
if tr -d '\r' < "$TMP/back.txt" | grep -qx copied-ok; then echo "In the main Codespace: $MAIN_PATH/$DEST/"; else echo "Copying back failed; the report is here: $REPORT"; fi
[ "$conclusion" = success ] && echo "Device tests: passed." || { echo "Device tests: something failed (see above)."; exit 1; }
BINST_EOF_0
  chmod 755 'device-tests.sh.new'
}

write_1() {
  mkdir -p "$(dirname 'ci/device-tests-run.sh')"
  cat > 'ci/device-tests-run.sh.new' <<'BINST_EOF_1'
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
  adb logcat -d -v time 2>/dev/null | grep -E 'ReactNativeJS|ReactNative|AndroidRuntime|FATAL|com\.classroom|okhttp|SSL|Network|Unable to resolve' | grep -viE 'bearer |authorization|refresh_?token|access_?token|cookie|password' | tail -n 300 > "$OUTDIR/probe-logcat.txt"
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
BINST_EOF_1
  chmod 755 'ci/device-tests-run.sh.new'
}

write_2() {
  mkdir -p "$(dirname '.github/workflows/device-tests.yml')"
  cat > '.github/workflows/device-tests.yml.new' <<'BINST_EOF_2'
# .github/workflows/device-tests.yml — Android device tests on a GitHub runner (V12-22)
#
# Started by device-tests.sh in this repository's Codespace, never by a push: it uploads the
# APKs and the Maestro flows as an encrypted release asset, sets the test data as secrets and
# dispatches this workflow. The runner starts an Android emulator (hardware accelerated) and
# runs ci/device-tests-run.sh; the report and the screenshots of failed flows come back as the
# artifact "device-tests-report".
name: device-tests

on:
  workflow_dispatch:
    inputs:
      tag:
        description: Release tag holding the encrypted test bundle (made by device-tests.sh)
        required: true
      api:
        description: Android API level of the emulator
        required: true
        default: "34"
      only:
        description: One flow only, on the release build (empty = every cell)
        required: false
        default: ""

permissions:
  contents: read

concurrency:
  group: device-tests
  cancel-in-progress: false

jobs:
  device-tests:
    runs-on: ubuntu-latest
    timeout-minutes: 150
    steps:
      - uses: actions/checkout@v4

      - name: Hardware acceleration for the emulator
        run: |
          if [ ! -e /dev/kvm ]; then
            echo "::error::This runner has no /dev/kvm, so the Android emulator cannot run here."
            exit 1
          fi
          echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666", OPTIONS+="static_node=kvm"' | sudo tee /etc/udev/rules.d/99-kvm4all.rules >/dev/null
          sudo udevadm control --reload-rules
          sudo udevadm trigger --name-match=kvm

      - name: The test bundle
        env:
          GH_TOKEN: ${{ github.token }}
          TAG: ${{ inputs.tag }}
          DEVICE_TESTS_KEY: ${{ secrets.DEVICE_TESTS_KEY }}
        run: bash ci/device-tests-run.sh fetch

      - name: Device tests
        env:
          API_LEVEL: ${{ inputs.api }}
          ONLY: ${{ inputs.only }}
          E2E_EMAIL: ${{ secrets.E2E_EMAIL }}
          E2E_PASSWORD: ${{ secrets.E2E_PASSWORD }}
          E2E_PEER: ${{ secrets.E2E_PEER }}
          E2E_PEER_EMAIL: ${{ secrets.E2E_PEER_EMAIL }}
          E2E_SPACE: ${{ secrets.E2E_SPACE }}
          E2E_SPACE_ID: ${{ secrets.E2E_SPACE_ID }}
          E2E_ZONE_CODE: ${{ secrets.E2E_ZONE_CODE }}
          E2E_PERSONA: ${{ secrets.E2E_PERSONA }}
          E2E_PERSONA_DEFAULT: ${{ secrets.E2E_PERSONA_DEFAULT }}
          E2E_LINK_ORIGIN: ${{ secrets.E2E_LINK_ORIGIN }}
        run: bash ci/device-tests-run.sh run

      - name: Report
        if: always()
        uses: actions/upload-artifact@v4
        with:
          name: device-tests-report
          path: device-tests-out/
          retention-days: 7
          if-no-files-found: warn
          # Maestro keeps its screenshots in a hidden .maestro folder.
          include-hidden-files: true
BINST_EOF_2
  chmod 644 '.github/workflows/device-tests.yml.new'
}

write_3() {
  mkdir -p "$(dirname 'device-tests-diagnose.sh')"
  cat > 'device-tests-diagnose.sh.new' <<'BINST_EOF_3'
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
BINST_EOF_3
  chmod 755 'device-tests-diagnose.sh.new'
}

echo "Writing the files ..."
if [ -f device-tests.sh ] && [ "$(sha device-tests.sh)" != "$PREV_DEVICE_TESTS" ] && ! grep -q 'GitHub runner' device-tests.sh; then
  cp device-tests.sh "device-tests.sh.before-$STAMP"
  echo "  your device-tests.sh differed from the delivered one: kept as device-tests.sh.before-$STAMP"
fi
write_0; [ "$(sha 'device-tests.sh.new')" = "118d64e37d873be645f1730ab1645eca94d5a1aac3553872cbca3a19cd3f960f" ] || { rm -f 'device-tests.sh.new'; echo "STOPPED: device-tests.sh came out damaged (checksum)."; exit 1; }
mv -f 'device-tests.sh.new' 'device-tests.sh'; echo "  device-tests.sh"
write_1; [ "$(sha 'ci/device-tests-run.sh.new')" = "676ec320f17857707c0ae428a9a86739883fc6a4c7dc60101062490ef85ebf71" ] || { rm -f 'ci/device-tests-run.sh.new'; echo "STOPPED: ci/device-tests-run.sh came out damaged (checksum)."; exit 1; }
mv -f 'ci/device-tests-run.sh.new' 'ci/device-tests-run.sh'; echo "  ci/device-tests-run.sh"
write_2; [ "$(sha '.github/workflows/device-tests.yml.new')" = "07c355fe98610e96ec2bfdb42aec23a6e0d99c87bc37f771936fb82cd6dfd5b0" ] || { rm -f '.github/workflows/device-tests.yml.new'; echo "STOPPED: .github/workflows/device-tests.yml came out damaged (checksum)."; exit 1; }
mv -f '.github/workflows/device-tests.yml.new' '.github/workflows/device-tests.yml'; echo "  .github/workflows/device-tests.yml"
write_3; [ "$(sha 'device-tests-diagnose.sh.new')" = "246fa449b2564f49a432bf5487ba833b1a6ff1ba7cb68278c62fdf184a704532" ] || { rm -f 'device-tests-diagnose.sh.new'; echo "STOPPED: device-tests-diagnose.sh came out damaged (checksum)."; exit 1; }
mv -f 'device-tests-diagnose.sh.new' 'device-tests-diagnose.sh'; echo "  device-tests-diagnose.sh"
bash -n device-tests.sh && bash -n ci/device-tests-run.sh && bash -n device-tests-diagnose.sh

git add device-tests.sh device-tests-diagnose.sh ci/device-tests-run.sh .github/workflows/device-tests.yml
if git diff --cached --quiet; then
  echo "Nothing new to commit."
else
  git commit -q -m "Device tests on a GitHub runner (V12-22)"
  echo "Committed: $(git log -1 --format='%h %s')"
fi

# Push. The Codespace's own token may not push workflow files; the GitHub CLI login can, with
# the "workflow" permission.
echo "Pushing ..."
branch="$(git rev-parse --abbrev-ref HEAD)"
git pull -q --rebase --autostash origin "$branch" 2>/dev/null || true
if git push -q origin "HEAD:$branch" 2>"/tmp/builder-push-$STAMP.log"; then
  echo "Pushed to origin/$branch."
else
  if ! "${GH[@]}" auth status 2>&1 | grep -q "'workflow'"; then
    echo ""
    echo "GitHub refused the workflow file: the login needs the \"workflow\" permission. Once:"
    echo "  env -u GITHUB_TOKEN gh auth refresh -h github.com -s workflow"
    echo "(it shows a code; open https://github.com/login/device, enter it, allow). Then run this again:"
    echo "  bash builder-device-tests-install.sh"
    exit 1
  fi
  if git -c credential.helper= -c 'credential.helper=!env -u GITHUB_TOKEN -u GH_TOKEN gh auth git-credential' push -q origin "HEAD:$branch" 2>>"/tmp/builder-push-$STAMP.log"; then
    echo "Pushed to origin/$branch (with the GitHub CLI login)."
  else
    sed 's/^/  | /' "/tmp/builder-push-$STAMP.log" | tail -n 8
    echo "STOPPED: the push failed (above)."
    exit 1
  fi
fi
rm -f "/tmp/builder-push-$STAMP.log"
echo ""
echo "Done. Next, with the main Codespace's server running and apps/mobile/e2e/.env complete there:"
echo "  bash device-tests.sh --open-ports"
echo "It builds two extra APKs, sets the test data as Actions secrets, starts the workflow and follows it"
echo "(an hour or more for every cell); the report comes back here and into the main Codespace."


