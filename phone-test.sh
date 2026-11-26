#!/usr/bin/env bash
# =============================================================================
# phone-test.sh — opens the main Codespace's server for your own emulator or phone
# (Classroom Platform v12.1 · V12-22)
#
# The APKs of build-apk.sh talk to the main Codespace's server through its forwarded port 4000.
# GitHub lets only you through a private port, in a browser — an app is refused. This script
#
#   1. makes port 4000 of the main Codespace public (5173, the web app, too when it is forwarded:
#      links the app opens in the browser go there),
#   2. checks that the server answers there with everything the app needs: the API, files (/s3)
#      and the live connection (/socket.io),
#   3. keeps the main Codespace awake while you test,
#   4. and puts the ports back as they were when you press Enter (or Ctrl+C).
#
# Run in the builder Codespace, after bash build-apk.sh:
#   bash phone-test.sh [main-codespace-name]
#
# While it waits: install app-development-release.apk (the main Codespace's android-apk folder:
# right click → Download) on an emulator (drag the file onto its window) or a phone (open the
# file; allow installing from this source once) and sign in with an account of that server.
# Anyone who has the address can reach the development server while the port is public: do not
# leave this running.
# =============================================================================
set -uo pipefail
export LC_ALL=C

MAIN="${1:-}"
case "$MAIN" in -h|--help) sed -n '2,25p' "$0"; exit 0 ;; -*) echo "Unknown option: $MAIN (see --help)" >&2; exit 2 ;; esac
MAIN_REPO="${MAIN_REPO:-Goldenboypy/sfuclass_07}"
MAIN_PATH="${MAIN_PATH:-/workspaces/sfuclass_07}"
GH=(env -u GITHUB_TOKEN -u GH_TOKEN gh)
stop() { echo; echo "STOPPED: $*"; exit 1; }
TMP="$(mktemp -d)"
PORTS_TO_RESTORE=()
KEEPALIVE_PID=""

cleanup() {
  [ -n "$KEEPALIVE_PID" ] && kill "$KEEPALIVE_PID" 2>/dev/null
  if [ "${#PORTS_TO_RESTORE[@]}" -gt 0 ]; then
    if "${GH[@]}" codespace ports visibility "${PORTS_TO_RESTORE[@]}" -c "$MAIN" >/dev/null 2>&1; then
      echo "Ports of the main Codespace back as they were: ${PORTS_TO_RESTORE[*]}"
    else
      echo "Could not put the ports back (${PORTS_TO_RESTORE[*]}): set them to Private in the main Codespace's Ports tab."
    fi
  fi
  rm -rf -- "${TMP:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

"${GH[@]}" codespace list --limit 1 >/dev/null 2>&1 || stop "the GitHub CLI has no access to your Codespaces: env -u GITHUB_TOKEN gh auth login -h github.com -s codespace -w"
if [ -z "$MAIN" ]; then
  mapfile -t found < <("${GH[@]}" codespace list --repo "$MAIN_REPO" --json name --jq '.[].name' 2>/dev/null | grep -v "^${CODESPACE_NAME:-none}$" || true)
  case "${#found[@]}" in
    0) stop "no Codespace of $MAIN_REPO found." ;;
    1) MAIN="${found[0]}" ;;
    *) stop "several Codespaces of $MAIN_REPO: name the one to use: bash phone-test.sh <codespace-name>" ;;
  esac
fi
DOMAIN="${GITHUB_CODESPACES_PORT_FORWARDING_DOMAIN:-app.github.dev}"
API_URL="https://${MAIN}-4000.${DOMAIN}"
echo "Main Codespace: $MAIN"

"${GH[@]}" codespace ports -c "$MAIN" --json sourcePort,visibility --jq '.[] | "\(.sourcePort):\(.visibility)"' > "$TMP/ports.txt" 2>"$TMP/ports.log" \
  || stop "the main Codespace's ports could not be read: $(tail -n 1 "$TMP/ports.log")"
grep -q '^4000:' "$TMP/ports.txt" || stop "port 4000 is not forwarded in the main Codespace: its server is not running. Start it there, then run this again."

# 4000 always; 5173 only when it is forwarded (a port that is not there makes GitHub refuse the change).
to_open=()
for port in 4000 5173; do
  was="$(sed -n "s/^$port://p" "$TMP/ports.txt" | head -n 1)"
  [ -n "$was" ] || continue
  [ "$was" = public ] && continue
  to_open+=("$port:public")
  PORTS_TO_RESTORE+=("$port:$was")
done
if [ "${#to_open[@]}" -gt 0 ]; then
  echo "Making ${to_open[*]%%:*} of the main Codespace public ..."
  if ! "${GH[@]}" codespace ports visibility "${to_open[@]}" -c "$MAIN" >"$TMP/visibility.txt" 2>&1; then
    tail -n 5 "$TMP/visibility.txt" | sed 's/^/  | /'
    PORTS_TO_RESTORE=()
    stop "GitHub refused to change the port visibility. Set port 4000 to Public in the main Codespace's Ports tab (right click → Port Visibility) for the test, and back to Private afterwards."
  fi
fi

code=""
for _ in 1 2 3 4 5 6; do
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$API_URL/healthz" 2>/dev/null || true)"
  [ "$code" = 200 ] && break
  sleep 5
done
[ "$code" = 200 ] || stop "the server does not answer at $API_URL/healthz (HTTP ${code:-none}): start it in the main Codespace."
case "$(curl -s --max-time 20 "$API_URL/__phone-gateway" 2>/dev/null || true)" in
  *'"gateway"'*) ;;
  *) stop "the server has no development gateway for phones: in the main Codespace run phone-gateway-install.sh, then restart the server." ;;
esac
# S3 storage of any kind (MinIO, SeaweedFS) and the realtime service over WebSocket, as device-tests.sh checks them.
storage_head="$(curl -s -D - -o /dev/null --max-time 20 "$API_URL/s3/" 2>/dev/null | tr -d '\r' || true)"
storage="$(printf '%s\n' "$storage_head" | awk 'NR==1{print $2}')"
[[ "$storage" =~ ^(200|403|404)$ ]] && printf '%s\n' "$storage_head" | grep -qi '^x-amz-request-id:' && storage=200
live="$(curl -s -i -N --http1.1 --max-time 10 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "$API_URL/socket.io/?EIO=4&transport=websocket" 2>/dev/null | head -n 1 | tr -d '\r' || true)"
[[ "$live" == *" 101"* ]] && live='0{websocket}' || live="$(curl -s --max-time 20 "$API_URL/socket.io/?EIO=4&transport=polling" 2>/dev/null | head -c 12 || true)"
echo "Server:           $API_URL — answers"
if [ "$storage" = 200 ]; then echo "Files:            reachable"; else echo "Files:            NOT reachable (HTTP ${storage:-none}): start the containers in the main Codespace (npm run dev:infra); files will not send"; fi
case "$live" in 0\{*) echo "Live connection:  reachable" ;; *) echo "Live connection:  NOT reachable: start the server with its realtime service (npm run dev -w @classroom/server); new messages arrive only after reopening a chat" ;; esac
grep -q '^5173:' "$TMP/ports.txt" && echo "Web app:          https://${MAIN}-5173.${DOMAIN} (links the app opens in the browser)" \
  || echo "Web app:          port 5173 is not forwarded; links the app opens in the browser will not load (the app itself does not need it)"

# Keeps the main Codespace from stopping for inactivity while you test.
( trap 'kill $(jobs -p) 2>/dev/null; exit 0' TERM
  while true; do
    "${GH[@]}" codespace ssh -c "$MAIN" -- true </dev/null >/dev/null 2>&1
    sleep 240 &
    wait $!
  done ) </dev/null >/dev/null 2>&1 &
KEEPALIVE_PID=$!

cat <<TEXT

Ready. The app can reach the server now.

  The APK:   app-development-release.apk
             in the main Codespace's Explorer: android-apk → right click → Download
  Emulator:  Android Studio → Device Manager → start a device (Android 7 or newer; the APK runs
             on x86_64 and arm64), then drag the APK onto the emulator window
  Phone:     copy the APK to the phone, open it, allow installing from this source once
  Sign in:   with an account of this development server (for example a demo account of
             npm run db:seed other than the two test accounts in apps/mobile/e2e/.env, whose
             chat the device tests reset)

  Not possible against a Codespace: sound and video in Zones and calls. GitHub forwards web
  traffic only, not the media ports; that needs a server with a public address.

Press Enter when you are done: the ports go back to private.
TEXT
read -r _ || true
