#!/usr/bin/env bash
# =====================================================================================
# collect-chat-v13-app.sh — MAIN Codespace, repository root. Read-only.
#
# The last app code the installer for C5's app half and the app's chat data saver touches:
#   1  the app's checks as they are now: typecheck and tests (the baseline the installer keeps)
#   2  navigation (route types, the navigator), the settings screens to mirror, the tests that
#      check every route and setting
#   3  community: how the app opens a space and makes one, the space's ⋯ menu, the admin tabs
#      (Segments), the ui kit's Sheet, Button and ListRow (test IDs, labels)
#   4  the chat screens' picture previews (ThreadScreen, SpaceChatScreen, RoomChat)
#   5  Maestro: the flows and scripts a new flow builds on (settings, files, test data)
# Prints only files tracked by git, never .env values; each file with its line count and sha256.
# Report: chat-v13-app-report.txt in the repository folder. Deletes itself.
# =====================================================================================
set -uo pipefail
export LC_ALL=C.UTF-8 GIT_OPTIONAL_LOCKS=0 NO_COLOR=1 FORCE_COLOR=0 CI=1

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || true)"
if [ -z "$ROOT" ] || [ ! -d "$ROOT/apps/mobile/src" ] || [ ! -d "$ROOT/packages/core-client" ]; then
  echo "Run this in the main Codespace, inside the repository (apps/mobile/src is missing here)." >&2
  exit 1
fi
cd "$ROOT" || exit 1
SELF="$(readlink -f "$0" 2>/dev/null || echo "$0")"
REPORT="$ROOT/chat-v13-app-report.txt"
SHOWN="$(mktemp)"
trap 'rm -f "$SHOWN"; rm -f -- "$SELF"' EXIT

mask() {
  sed -E 's/\x1b\[[0-9;]*[A-Za-z]//g
          s#://[^ /@]+@#://…@#g
          s/(([A-Za-z0-9_]*(PASSWORD|SECRET|TOKEN|KEY|password|secret)[A-Za-z0-9_]*)"?[[:space:]]*[=:][[:space:]]*)[^[:space:],;}]+/\1…/g'
}
h() { printf '\n## %s\n' "$*"; }
tracked() { git ls-files --error-unmatch -- "$1" >/dev/null 2>&1; }
show() { # path [max lines]
  local f="$1" max="${2:-900}" n
  grep -qxF -- "$f" "$SHOWN" && return 0
  if ! tracked "$f"; then echo "----- $f: not in git"; return 0; fi
  echo "$f" >> "$SHOWN"
  n="$(wc -l < "$f" | tr -d ' ')"
  echo "----- BEGIN $f ($n lines, sha256 $(sha256sum -- "$f" | cut -c1-64))"
  if [ "$n" -le "$max" ]; then cat -- "$f"; else head -n "$max" -- "$f"; echo "[… $((n - max)) more lines not shown]"; fi
  [ -n "$(tail -c1 -- "$f")" ] && echo
  echo "----- END $f"
}
shas() { local f; for f in "$@"; do printf '  %s  %s\n' "$( [ -f "$f" ] && sha256sum -- "$f" | cut -c1-12 || echo missing)" "$f"; done; }
grepc() { git grep -n -I -E "$@" 2>/dev/null | cut -c1-240 | sed 's/^/  /'; }

main() {
  echo "Chat v13 · collect for the app: C5's community-admin flow and the chat data saver"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)  HEAD: $(git log -1 --format='%h %s' | cut -c1-60)  branch: $(git branch --show-current)  clean: $([ -z "$(git status --porcelain)" ] && echo yes || echo no)"
  echo "free disk: $(df -h . | awk 'NR==2{print $4 " of " $2 " (" $5 " used)"}')"

  # ---------------------------------------------------------------------------------
  h "1. The app's checks now (the baseline)"
  local t0 rc
  t0=$(date +%s)
  timeout 600 npm run typecheck -w @classroom/mobile > /tmp/chat-v13-app-tsc.txt 2>&1; rc=$?
  echo "typecheck: exit $rc in $(( $(date +%s) - t0 )) s"
  grep -E 'error TS' /tmp/chat-v13-app-tsc.txt | head -25 | sed 's/^/  /'
  [ "$rc" -ne 0 ] && tail -n 8 /tmp/chat-v13-app-tsc.txt | sed 's/^/  | /'
  t0=$(date +%s)
  timeout 600 npm test -w @classroom/mobile > /tmp/chat-v13-app-test.txt 2>&1; rc=$?
  echo "tests: exit $rc in $(( $(date +%s) - t0 )) s"
  grep -E '^# (tests|suites|pass|fail|cancelled|skipped)' /tmp/chat-v13-app-test.txt | sed 's/^/  /'
  grep -E '^not ok|^\s+not ok' /tmp/chat-v13-app-test.txt | head -20 | sed 's/^/  /'
  rm -f /tmp/chat-v13-app-tsc.txt /tmp/chat-v13-app-test.txt
  echo "checksums of files the installer may change or I already hold (first 12):"
  shas apps/mobile/src/chatkit/MessageFiles.tsx apps/mobile/src/chatkit/types.ts apps/mobile/src/chatkit/index.ts \
    apps/mobile/src/screens/settings/settingsKit.tsx apps/mobile/src/screens/settings/SettingsHomeScreen.tsx \
    apps/mobile/src/screens/settings/LessonSettingsScreen.tsx apps/mobile/src/navigation/routes.ts \
    apps/mobile/src/screens/community/admin/MembersScreen.tsx apps/mobile/src/screens/community/admin/RolesScreen.tsx \
    apps/mobile/src/screens/community/admin/WelcomeMessageScreen.tsx apps/mobile/src/screens/community/admin/adminKit.ts \
    apps/mobile/src/models/settingsModel.ts apps/mobile/e2e/run.sh packages/core-client/src/api/profileApi.ts \
    packages/app-logic/src/format/preferences.ts apps/mobile/src/platform/network.ts

  # ---------------------------------------------------------------------------------
  h "2. Navigation and settings"
  show apps/mobile/src/navigation/types.ts 400
  show apps/mobile/src/navigation/RootNavigator.tsx 420
  show apps/mobile/src/screens/settings/LessonSettingsScreen.tsx 200
  show apps/mobile/src/screens/settings/AppearanceSettingsScreen.tsx 200
  echo "settings and routes in the app's tests:"
  grepc 'SETTINGS_ROUTES|APP_ROUTES|SettingsLessons|dataSaver|settings-' -- 'apps/mobile/tests/*' | head -40
  show apps/mobile/tests/settings.test.mts 200
  show apps/mobile/tests/screens.test.mts 220
  echo "the web's chat data saver tab (the app mirrors it):"
  show apps/web/src/components/Settings/DataSaverSettings.jsx 160
  grepc "data-saver|Data saver" -- apps/web/src/pages/SettingsPage.jsx apps/web/src/components/Settings/settingsIndex.js | head -12

  # ---------------------------------------------------------------------------------
  h "3. Community: opening and making a space, the ⋯ menu, the admin tabs, the ui kit"
  echo "where the app lists and makes spaces:"
  grepc "My spaces|Create space|Create a space|New space|createSpace|tab=new|What kind|Who gets in" -- 'apps/mobile/src/*' | head -40
  mapfile -t make < <(git grep -l -I -E "createSpace|Create space|New space" -- 'apps/mobile/src/screens/*' 2>/dev/null | head -2)
  local f
  for f in "${make[@]}"; do show "$f" 700; done
  show apps/mobile/src/screens/community/SpaceScreen.tsx 1000
  show apps/mobile/src/screens/community/communityKit.tsx 400
  show apps/mobile/src/models/communityAdminModel.ts 300
  echo "the ui kit (Sheet, Button, ListRow, Input): files and their props"
  git ls-files 'apps/mobile/src/ui/*' | while IFS= read -r f; do printf '  %6s  %s\n' "$(wc -l < "$f" | tr -d ' ')" "$f"; done
  for f in $(git ls-files 'apps/mobile/src/ui/*' | grep -E '/(Sheet|Button|ListRow|Input|index)\.tsx?$'); do show "$f" 320; done
  show apps/mobile/tests/communityAdmin.test.mts 160
  echo "spaces on the server: making and deleting (for a flow that cleans up after itself):"
  grepc "router\.(post|delete|patch)\(\s*['\"\`]/spaces" -- 'server/src/*' | head -20
  grepc "deleteSpace|Delete (this|the) space|archiveSpace|Archive (this|the) space" -- 'apps/mobile/src/*' 'apps/web/src/*' 'packages/core-client/src/*' | head -20

  # ---------------------------------------------------------------------------------
  h "4. Picture previews in the chat screens"
  grepc -A 24 "const loadPreview" -- apps/mobile/src/screens/messages/ThreadScreen.tsx apps/mobile/src/screens/community/SpaceChatScreen.tsx | head -120
  grepc -B 3 -A 8 "onLoadPreview" -- apps/mobile/src/screens/rooms/RoomChat.tsx | head -40
  grepc "cacheApiFile|export (async )?function cacheApiFile|export const cacheApiFile" -- 'apps/mobile/src/platform/*' | head -8

  # ---------------------------------------------------------------------------------
  h "5. Maestro"
  for f in apps/mobile/e2e/flows/01-sign-in.yaml apps/mobile/e2e/flows/04-upload-file.yaml apps/mobile/e2e/flows/06-change-setting.yaml apps/mobile/e2e/flows/10-media.yaml \
           apps/mobile/e2e/subflows/sign-in.yaml apps/mobile/e2e/subflows/open-peer-chat.yaml apps/mobile/e2e/subflows/pick-file-android.yaml apps/mobile/e2e/subflows/wait-synced.yaml; do
    show "$f" 140
  done
  show apps/mobile/e2e/fill-test-data.sh 220
  show apps/mobile/e2e/setup-test-data.sh 160
  show apps/mobile/e2e/test-devices.sh 80
  echo "fixtures: $(git ls-files 'apps/mobile/e2e/fixtures/*' | tr '\n' ' ')"
  echo "e2e/.env names (values are not shown): $( [ -f apps/mobile/e2e/.env ] && grep -oE '^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=' apps/mobile/e2e/.env | sed -E 's/^[[:space:]]*(export[[:space:]]+)?//; s/=$//' | tr '\n' ' ' || echo 'no file')"
  echo "the tab bar and the Me screen (how a flow reaches Settings):"
  grepc "tab-[a-z]+|testID=\"me-|'Settings'|APP_ROUTES\.Settings\b" -- 'apps/mobile/src/navigation/*' 'apps/mobile/src/screens/Me*' 'apps/mobile/src/screens/me/*' 'apps/mobile/src/screens/home/*' | head -30
}

main 2>&1 | mask > "$REPORT"
echo "Chat v13 · app collect written: chat-v13-app-report.txt ($(du -h "$REPORT" | cut -f1)) in the repository folder."
grep -E '^(typecheck|tests): exit|^  # (pass|fail)' "$REPORT" | sed 's/^/  /'
echo "Put the file in the drop zone (right-click it in the Explorer → Download, then drop it there). This script deleted itself."
