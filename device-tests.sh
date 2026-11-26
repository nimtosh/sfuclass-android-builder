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
if [ "$OPEN_PORTS" = 1 ]; then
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
# The app has one address, the API's. In development the API's port also carries the local file
# storage (/s3) and the realtime service's live connection (/socket.io): server/src/dev/phoneGateway.js
# in the main repository. Checked here, so a run never starts against a server without them.
# A port that was just made public can answer late: the gateway is asked up to six times.
gateway=""
for _ in 1 2 3 4 5 6; do
  gateway="$(curl -s --max-time 20 "$API_URL/__phone-gateway" 2>/dev/null || true)"
  case "$gateway" in *'"gateway"'*) break ;; esac
  sleep 5
done
case "$gateway" in
  *'"gateway"'*) ;;
  *)
    note ""
    note "The server at $API_URL has no development gateway for phones."
    note "In the main Codespace: run phone-gateway-install.sh, then restart the server (Ctrl+C in its"
    note "terminal, then start it again). Check there:  curl -s http://localhost:4000/__phone-gateway"
    stop "the server lacks the gateway (/s3 and /socket.io on the API's port)."
    ;;
esac
# The storage answers as S3, MinIO or SeaweedFS: any S3 answer through /s3 (it carries x-amz-request-id)
# shows the gateway reaches it. MinIO's own health path does not exist in SeaweedFS (403 there).
# The storage and the live connection are asked up to six times: a port that was just made public
# can drop a request or two.
for _ in 1 2 3 4 5 6; do
  storage_head="$(curl -s -D - -o /dev/null --max-time 20 "$API_URL/s3/" 2>/dev/null | tr -d '\r' || true)"
  storage_code="$(printf '%s\n' "$storage_head" | awk 'NR==1{print $2}')"
  [[ "$storage_code" =~ ^(200|403|404)$ ]] && break
  sleep 5
done
if ! { [[ "$storage_code" =~ ^(200|403|404)$ ]] && printf '%s\n' "$storage_head" | grep -qi '^x-amz-request-id:'; }; then
  note ""
  note "The file storage does not answer through the server ($API_URL/s3, HTTP ${storage_code:-none})."
  note "In the main Codespace: start the containers (npm run dev:infra) and check that S3_ENDPOINT is set."
  stop "the file storage is not reachable; files would go \"Not sent\"."
fi
# The realtime service takes WebSocket only (server/src/realtime/index.js): a WebSocket handshake
# (101); a server that still offers long polling passes as before.
live=""
for _ in 1 2 3 4 5 6; do
  live="$(curl -s -i -N --http1.1 --max-time 10 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "$API_URL/socket.io/?EIO=4&transport=websocket" 2>/dev/null | head -n 1 | tr -d '\r' || true)"
  [[ "$live" == *" 101"* ]] && break
  live="$(curl -s --max-time 20 "$API_URL/socket.io/?EIO=4&transport=polling" 2>/dev/null | head -c 12 || true)"
  case "$live" in 0\{*) break ;; esac
  sleep 5
done
case "$live" in
  *" 101"*|0\{*) note "Server: files (/s3) and the live connection (/socket.io) answer on the same address." ;;
  *)
    note ""
    note "The live connection does not answer at $API_URL/socket.io (new messages and calls arrive through it)."
    note "In the main Codespace: start the server with the realtime service (npm run dev -w @classroom/server"
    note "starts both; its output shows \"realtime service listening\")."
    stop "the live connection (/socket.io) is not reachable."
    ;;
esac

# Keeps the main Codespace from stopping for inactivity while the runner uses its server.
# Detached from the terminal (stdin from /dev/null), and it takes its sleep and ssh with it when it
# is stopped, so nothing of it is left on the terminal after the run.
( trap 'kill $(jobs -p) 2>/dev/null; exit 0' TERM
  while true; do
    "${GH[@]}" codespace ssh -c "$MAIN" -- true </dev/null >/dev/null 2>&1
    sleep 240 &
    wait $!
  done ) </dev/null >/dev/null 2>&1 &
KEEPALIVE_PID=$!

# A clean start for the chat flows: every run signs the test accounts in on a fresh emulator, whose
# end-to-end device is never signed out, and their chat stays encrypted for devices that no longer
# exist. apps/mobile/e2e/test-devices.sh --reset (main Codespace) signs out those app devices
# (browser devices stay) and turns the test accounts' chat back into a plain one, before and after
# every run.
sign_out_test_devices() {
  local when="$1" out
  out="$("${GH[@]}" codespace ssh -c "$MAIN" -- bash -s -- "$MAIN_PATH" 2>>"$LOGDIR/remote.log" <<'REMOTE' || true
set -uo pipefail
cd "$1"
if [ -f apps/mobile/e2e/test-devices.sh ]; then
  bash apps/mobile/e2e/test-devices.sh --reset
else
  echo "apps/mobile/e2e/test-devices.sh is not in the main Codespace yet (mobile-e2ee-devices-fix.sh adds it)"
fi
REMOTE
)"
  out="$(printf '%s\n' "$out" | tr -d '\r' | sed -E 's/^(main test account|chat partner): active.*/\1:/' | grep -E '^(main test account|chat partner|their chat)|signed out|reset|not set|no such|not running|not in the main' || true)"
  if [ -n "$out" ]; then
    note "Test accounts' devices and chat ($when):"
    printf '%s\n' "$out" | sed 's/^/  /' | tee -a "$REPORT"
  else
    note "Test accounts' devices and chat ($when): the main Codespace did not answer (see $LOGDIR/remote.log)."
  fi
}

sign_out_test_devices "before the run"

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

sign_out_test_devices "after the run"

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
