#!/usr/bin/env bash
# Builds Isotope for release, signs it with Developer ID, notarizes and staples
# it when credentials are stored, and installs it to /Applications.
#
# project.yml stays ad-hoc so a clone builds without anyone's certificate; the
# Developer ID identity is applied here, as build-setting overrides.
#
# Notarization reads a notarytool keychain profile (default "isotope-notary").
# Create it once with:
#   xcrun notarytool store-credentials isotope-notary \
#     --apple-id <apple-id> --team-id 627Y9R25T5
# Without the profile the build is still Developer ID signed; it just is not
# notarized, and the script says so.
set -euo pipefail

cd "$(dirname "$0")/.."

TEAM_ID="627Y9R25T5"
CERT_NAME="Developer ID Application"
PROFILE="${NOTARY_PROFILE:-isotope-notary}"

# Quitting the app mid-flash or mid-copy can leave a drive half written, and
# nothing in the app protects against it. Refuse to go on while Isotope holds
# a raw disk or a file on a mounted volume open, or while diskutil or authopen
# runs. `authopen` exits once it has handed over the descriptor, so the lsof
# check is what sees a flash; the process checks catch the moments around it.
# The script runs this twice: first thing, so a busy drive costs no build, and
# again right before the quit, because the build takes minutes.
drive_busy() {
  command -v lsof >/dev/null 2>&1 || { echo "error: lsof not found; cannot tell whether Isotope is writing to a drive" >&2; return 0; }
  # lsof exits 1 when it finds nothing. Anything else is a failed lookup, which
  # must not read as "clear", so treat that as busy too.
  local open rc=0
  open=$(lsof -c Isotope 2>/dev/null) || rc=$?
  if [ "$rc" -gt 1 ]; then
    echo "error: lsof failed (exit $rc); cannot tell whether Isotope is writing to a drive" >&2
    return 0
  fi
  # A running Isotope always has rows (cwd, its executable) and lsof exits 0,
  # so anything else while it runs is a failed or partial lookup.
  local prc=0
  pgrep -x Isotope >/dev/null 2>&1 || prc=$?
  if [ "$prc" -gt 1 ]; then
    echo "error: pgrep failed (exit $prc); cannot tell whether Isotope is running" >&2
    return 0
  fi
  if [ "$prc" -eq 0 ] && { [ -z "$open" ] || [ "$rc" -ne 0 ]; }; then
    echo "error: lsof gave no complete answer for a running Isotope; cannot tell whether it is writing to a drive" >&2
    return 0
  fi
  local grc=0
  printf '%s\n' "$open" | grep -E ' /dev/r?disk| /Volumes/' >/dev/null || grc=$?
  if [ "$grc" -eq 0 ]; then
    echo "error: Isotope has a disk or a file on a mounted volume open" >&2
    return 0
  elif [ "$grc" -gt 1 ]; then
    echo "error: grep failed (exit $grc); cannot tell whether Isotope is writing to a drive" >&2
    return 0
  fi
  local name
  for name in diskutil authopen; do
    prc=0
    pgrep -x "$name" >/dev/null 2>&1 || prc=$?
    if [ "$prc" -eq 0 ]; then
      echo "error: $name is running" >&2
      return 0
    elif [ "$prc" -gt 1 ]; then
      echo "error: pgrep failed (exit $prc); cannot tell whether $name is running" >&2
      return 0
    fi
  done
  return 1
}

# Prints the SHA-1 of the valid Developer ID identity for TEAM_ID that expires
# last. A renewed certificate has the same name as the one it replaces, so the
# name alone is ambiguous to codesign and leaves the choice to xcodebuild.
signing_identity() {
  local listed shas certs sha end secs best="" latest=0
  listed=$(security find-identity -v -p codesigning) || { echo "error: security could not list the signing identities" >&2; return 1; }
  shas=$(printf '%s\n' "$listed" | awk -v name="\"$CERT_NAME: " -v team="($TEAM_ID)\"" \
    'index($0, name) && substr($0, length($0) - length(team) + 1) == team { print $2 }')
  [ -n "$shas" ] || { echo "error: no valid \"$CERT_NAME\" identity for team $TEAM_ID in the keychain" >&2; return 1; }
  certs=$(security find-certificate -a -Z -p -c "$CERT_NAME") || { echo "error: security could not read the signing certificates" >&2; return 1; }
  for sha in $shas; do
    # Absolute paths: Homebrew's openssl and date take other options.
    if ! end=$(printf '%s\n' "$certs" | awk -v sha="$sha" '/^SHA-1 hash: /{ on = ($3 == sha) } on' | /usr/bin/openssl x509 -noout -enddate) ||
      ! secs=$(LC_ALL=C /bin/date -j -u -f '%b %e %T %Y %Z' "${end#notAfter=}" +%s); then
      echo "error: could not read the expiry date of signing certificate $sha" >&2
      return 1
    fi
    if [ "$secs" -gt "$latest" ]; then
      latest=$secs best=$sha
    fi
  done
  echo "Signing with the \"$CERT_NAME\" certificate that expires $(/bin/date -u -r "$latest" +%F)" >&2
  echo "$best"
}

if drive_busy; then
  echo "Not releasing: Isotope may be writing to a drive. When it is idle, retry with: git commit --amend --no-edit" >&2
  exit 75
fi

IDENTITY=$(signing_identity)

xcodegen generate >/dev/null

SIGNING=(
  CODE_SIGN_STYLE=Manual
  CODE_SIGN_IDENTITY="$IDENTITY"
  DEVELOPMENT_TEAM="$TEAM_ID"
  OTHER_CODE_SIGN_FLAGS=--timestamp
  # Xcode adds get-task-allow (debugger attach) unless told not to, and the
  # notary service rejects any executable that carries it.
  CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO
)

xcodebuild -project Isotope.xcodeproj -scheme Isotope -configuration Release \
  "${SIGNING[@]}" build -quiet

PRODUCTS=$(xcodebuild -project Isotope.xcodeproj -scheme Isotope -configuration Release \
  "${SIGNING[@]}" -showBuildSettings 2>/dev/null | awk '/ BUILT_PRODUCTS_DIR =/{print $3}')
APP="$PRODUCTS/Isotope.app"

codesign --verify --strict --deep "$APP"
LEAF=$(mktemp -d)
codesign -d --extract-certificates="$LEAF/cert" "$APP"
SIGNED_BY=$(shasum -a 1 "$LEAF/cert0" | awk '{ print toupper($1) }')
rm -r "$LEAF"
if [ "$SIGNED_BY" != "$IDENTITY" ]; then
  echo "error: the app was signed with certificate $SIGNED_BY, not the chosen $IDENTITY" >&2
  exit 1
fi
codesign -dvv "$APP" 2>&1 | grep -E "^(Authority=Developer ID Application|TeamIdentifier)"

if xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1; then
  ZIP=$(mktemp -d)/Isotope.zip
  ditto -c -k --keepParent "$APP" "$ZIP"
  OUT=$(xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait --output-format json)
  ID=$(echo "$OUT" | plutil -extract id raw -)
  STATUS=$(echo "$OUT" | plutil -extract status raw -)
  if [ "$STATUS" != "Accepted" ]; then
    echo "error: notarization $STATUS ($ID)" >&2
    xcrun notarytool log "$ID" --keychain-profile "$PROFILE" >&2
    exit 1
  fi
  xcrun stapler staple "$APP"
  spctl --assess --type execute --verbose "$APP"
  rm -f "$ZIP"
else
  echo "warning: no notarytool profile \"$PROFILE\"; the build is signed but not notarized" >&2
fi

# Unconditional on purpose: a failed pgrep must not skip the check.
if drive_busy; then
  echo "Not installing: Isotope may be writing to a drive. The build is at $APP. When the app is idle, retry with: git commit --amend --no-edit" >&2
  exit 75
fi
if pgrep -x Isotope >/dev/null; then
  osascript -e 'quit app "Isotope"'
  while pgrep -x Isotope >/dev/null; do sleep 0.5; done
fi
ditto "$APP" /Applications/Isotope.app

# macOS also registers the build copy, under the same bundle ID, and the Dock
# can then show that copy's icon. Leave only the installed app registered.
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREGISTER" -u "$APP" || echo "warning: could not unregister $APP from LaunchServices" >&2
rm -r "$APP" || echo "warning: could not delete $APP" >&2

open /Applications/Isotope.app
/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" /Applications/Isotope.app/Contents/Info.plist
