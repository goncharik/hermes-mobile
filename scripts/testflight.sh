#!/usr/bin/env bash
#
# Archive, export, and upload a TestFlight build in one go. The upload reaches INTERNAL
# testers only; attaching an external group stays a separate, deliberate step.
#
# The build number comes from App Store Connect (latest + 1) and is written to
# Project.swift; committing that bump is left to you.
#
# Usage:
#   scripts/testflight.sh
# Env:
#   NO_UPLOAD=1     stop after the export, upload nothing
#   ALLOW_DIRTY=1   build despite uncommitted changes
#   TESTFLIGHT_ENV  config file (default: scripts/testflight.local.env, gitignored, else
#                   ${XDG_CONFIG_HOME:-~/.config}/hermes-mobile/testflight.env, which a
#                   fresh clone or worktree also finds; template: scripts/testflight.env.example)
#
set -euo pipefail
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

SCHEME="HermesMobile"
WORKSPACE="HermesMobile.xcworkspace"
BUNDLE_ID="me.honcharenko.HermesMobile"

fail() { echo "✗ $*" >&2; exit 1; }

# --- Config ---------------------------------------------------------------------------
USER_CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/hermes-mobile/testflight.env"
if [ -n "${TESTFLIGHT_ENV:-}" ]; then
  CONFIG="$TESTFLIGHT_ENV"
  [ -f "$CONFIG" ] || fail "No config at $CONFIG (from TESTFLIGHT_ENV)."
elif [ -f scripts/testflight.local.env ]; then
  CONFIG="scripts/testflight.local.env"
elif [ -f "$USER_CONFIG" ]; then
  CONFIG="$USER_CONFIG"
else
  fail "No config at scripts/testflight.local.env or $USER_CONFIG. Copy scripts/testflight.env.example to either and fill it in."
fi
# The ./ matters: `source` looks a slash-less name up in PATH first.
case "$CONFIG" in /*) ;; *) CONFIG="./$CONFIG" ;; esac
# shellcheck disable=SC1090
source "$CONFIG"

for name in ASC_PROFILE_NAME ASC_APP ASC_KEY_PATH ASC_KEY_ID ASC_ISSUER_ID \
  DEVELOPMENT_TEAM APP_PROFILE WIDGETS_PROFILE; do
  [ -n "${!name:-}" ] || fail "$name is not set in $CONFIG"
done
[ -f "$ASC_KEY_PATH" ] || fail "No App Store Connect API key at $ASC_KEY_PATH"

# --- Source state ---------------------------------------------------------------------
# Project.swift (the bump below, on a re-run) and Package.resolved (local SPM churn) are
# expected to be modified; anything else would ship code that is in no commit.
DIRTY="$(git status --porcelain -- . ':!Project.swift' ':!HermesKit/Package.resolved')"
if [ -n "$DIRTY" ] && [ "${ALLOW_DIRTY:-0}" != "1" ]; then
  echo "$DIRTY" >&2
  fail "Uncommitted changes. Commit them, or re-run with ALLOW_DIRTY=1."
fi
echo "▸ Building $(git rev-parse --abbrev-ref HEAD) at $(git log -1 --format='%h %s')"

# --- Build number ---------------------------------------------------------------------
project_value() { sed -n "s/^let $1: SettingValue = \"\(.*\)\"\$/\1/p" Project.swift; }
VERSION="$(project_value marketingVersion)"
CURRENT="$(project_value currentProjectVersion)"
[ -n "$VERSION" ] && [ -n "$CURRENT" ] || fail "Could not read the version from Project.swift"

BUILD="$(
  asc --profile "$ASC_PROFILE_NAME" builds next-build-number \
    --app "$ASC_APP" --version "$VERSION" --platform IOS --output json \
    | plutil -extract nextBuildNumber raw -o - -
)"
[[ "$BUILD" =~ ^[0-9]+$ ]] || fail "Unexpected next build number from App Store Connect: $BUILD"
# A higher number already set by hand wins.
[ "$CURRENT" -le "$BUILD" ] || BUILD="$CURRENT"
if [ "$CURRENT" != "$BUILD" ]; then
  sed -i '' "s/^let currentProjectVersion: SettingValue = .*/let currentProjectVersion: SettingValue = \"$BUILD\"/" Project.swift
fi
echo "▸ Version $VERSION ($BUILD)"

# One directory per build: a failed export can never leave an older IPA to be uploaded.
OUT="build/testflight/$BUILD"
ARCHIVE="$OUT/HermesMobile.xcarchive"
IPA="$OUT/export/HermesMobile.ipa"
rm -rf "$OUT"
mkdir -p "$OUT"

# Run a noisy step with its output in a log; surface the errors if it fails.
logged() {
  local log="$OUT/$1.log"; shift
  "$@" >"$log" 2>&1 && return
  grep -E "error:|FAILED" "$log" | sort -u | head -20 >&2 || tail -20 "$log" >&2
  fail "Failed. Full log: $log"
}

# --- Archive and export ---------------------------------------------------------------
if [ -n "${SIGNING_KEYCHAIN:-}" ]; then
  echo "▸ Unlocking the signing keychain"
  security unlock-keychain \
    -p "$(security find-generic-password -s "$SIGNING_KEYCHAIN_PASSWORD_ITEM" -w)" \
    "$SIGNING_KEYCHAIN"
fi

echo "▸ Generating project"
TUIST_DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" logged generate tuist generate --no-open

echo "▸ Archiving (takes a few minutes)…"
# AppIconDev: every TestFlight build is blue, Gold is for App Store releases only.
logged archive xcodebuild archive \
  -workspace "$WORKSPACE" -scheme "$SCHEME" -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$ARCHIVE" \
  -allowProvisioningUpdates -authenticationKeyPath "$ASC_KEY_PATH" \
  -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID" \
  CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  HERMES_APP_ICON=AppIconDev

# Manual signing: the API key cannot cloud-sign an export.
cat >"$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>teamID</key><string>$DEVELOPMENT_TEAM</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Apple Distribution</string>
  <key>provisioningProfiles</key>
  <dict>
    <key>$BUNDLE_ID</key><string>$APP_PROFILE</string>
    <key>$BUNDLE_ID.Widgets</key><string>$WIDGETS_PROFILE</string>
  </dict>
</dict>
</plist>
PLIST

echo "▸ Exporting…"
logged export xcodebuild -exportArchive -archivePath "$ARCHIVE" \
  -exportPath "$OUT/export" -exportOptionsPlist "$OUT/ExportOptions.plist"

IPA_BUILD="$(unzip -p "$IPA" 'Payload/HermesMobile.app/Info.plist' | plutil -extract CFBundleVersion raw -o - -)"
[ "$IPA_BUILD" = "$BUILD" ] || fail "The exported IPA is build $IPA_BUILD, expected $BUILD"
echo "▸ Exported $IPA"

# --- Upload ---------------------------------------------------------------------------
UPLOAD=(asc --profile "$ASC_PROFILE_NAME" builds upload --app "$ASC_APP" --ipa "$IPA")
if [ "${NO_UPLOAD:-0}" = "1" ]; then
  echo "✓ NO_UPLOAD=1, stopping here. To upload this build:"
  echo "    ${UPLOAD[*]}"
  exit 0
fi

echo "▸ Uploading…"
# No automatic retry: a failed call may still have landed, so check before repeating it.
"${UPLOAD[@]}" || {
  echo "✗ Upload failed. Check whether build $BUILD landed:" >&2
  echo "    asc --profile $ASC_PROFILE_NAME builds list --app $ASC_APP --platform IOS --limit 3" >&2
  echo "  If it did not, retry without rebuilding:" >&2
  echo "    ${UPLOAD[*]}" >&2
  exit 1
}

echo "✓ Uploaded $VERSION ($BUILD). Internal testers get it once Apple finishes processing."
if ! git diff --quiet -- Project.swift; then
  echo "  Commit the bump: git commit -m \"Set build number to $BUILD for TestFlight\" Project.swift"
fi
