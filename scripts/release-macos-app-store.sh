#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
product_dir="$repo_root/dist/macos/store"
app_dir="$product_dir/Tavu.app"
profile="${TAVU_PROVISIONING_PROFILE:-}"
app_identity="${TAVU_APPLE_DISTRIBUTION_IDENTITY:-}"
installer_identity="${TAVU_INSTALLER_DISTRIBUTION_IDENTITY:-}"
bundle_id="${TAVU_BUNDLE_ID:-com.kharion.razvorot}"
read -r default_version < "$repo_root/VERSION"
version="${TAVU_MARKETING_VERSION:-$default_version}"
build_number="${TAVU_BUILD_NUMBER:-12}"
upload="${TAVU_UPLOAD:-0}"

fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

[[ -s "$profile" ]] || fail "set TAVU_PROVISIONING_PROFILE to the Mac App Store .provisionprofile"
[[ -n "$app_identity" ]] || fail "set TAVU_APPLE_DISTRIBUTION_IDENTITY (Apple Distribution certificate)"
[[ -n "$installer_identity" ]] || fail "set TAVU_INSTALLER_DISTRIBUTION_IDENTITY (Mac Installer Distribution certificate)"
[[ "$build_number" =~ ^[1-9][0-9]*$ ]] || fail "TAVU_BUILD_NUMBER must be a positive integer"
security find-identity -v -p codesigning | grep -F -- "$app_identity" >/dev/null \
  || fail "Apple Distribution signing identity was not found: $app_identity"

profile_plist="$(mktemp -t tavu-profile).plist"
signing_entitlements="$(mktemp -t tavu-app-store-entitlements).plist"
trap 'rm -f "$profile_plist" "$signing_entitlements"' EXIT
security cms -D -i "$profile" > "$profile_plist"
profile_team="$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$profile_plist")"
profile_app_id="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$profile_plist" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' "$profile_plist")"
profile_expiry="$(/usr/libexec/PlistBuddy -c 'Print :ExpirationDate' "$profile_plist")"
[[ "$profile_app_id" == "$profile_team.$bundle_id" ]] \
  || fail "profile is for $profile_app_id, expected $profile_team.$bundle_id"
if ! /usr/bin/python3 - "$profile_plist" <<'PY'
import datetime, plistlib, sys
with open(sys.argv[1], "rb") as handle:
    expiry = plistlib.load(handle)["ExpirationDate"]
raise SystemExit(0 if expiry > datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None) else 1)
PY
then
  fail "provisioning profile expired on $profile_expiry"
fi
/usr/bin/python3 - "$profile_plist" "$signing_entitlements" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as handle:
    entitlements = plistlib.load(handle)["Entitlements"]
entitlements["com.apple.security.app-sandbox"] = True
entitlements["com.apple.security.files.user-selected.read-write"] = True
with open(sys.argv[2], "wb") as handle:
    plistlib.dump(entitlements, handle, fmt=plistlib.FMT_XML, sort_keys=True)
PY

TAVU_DISTRIBUTION=app-store \
TAVU_CODESIGN_IDENTITY="$app_identity" \
TAVU_PROVISIONING_PROFILE="$profile" \
TAVU_APP_STORE_ENTITLEMENTS="$signing_entitlements" \
TAVU_BUNDLE_ID="$bundle_id" \
TAVU_MARKETING_VERSION="$version" \
TAVU_BUILD_NUMBER="$build_number" \
  "$repo_root/scripts/build-macos-app.sh"

actual_id="$(codesign -d --verbose=4 "$app_dir" 2>&1 | sed -n 's/^Identifier=//p')"
[[ "$actual_id" == "$bundle_id" ]] || fail "signed bundle identifier is $actual_id"
entitlements="$(mktemp -t tavu-entitlements).plist"
trap 'rm -f "$profile_plist" "$signing_entitlements" "$entitlements"' EXIT
codesign -d --entitlements :- "$app_dir" > "$entitlements" 2>/dev/null
[[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$entitlements")" == "true" ]] \
  || fail "App Sandbox entitlement is missing"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.files.user-selected.read-write' "$entitlements")" == "true" ]] \
  || fail "user-selected file entitlement is missing"

pkg="$product_dir/Tavu-$version-$build_number-AppStore.pkg"
rm -f "$pkg"
productbuild --component "$app_dir" /Applications --sign "$installer_identity" "$pkg"
pkgutil --check-signature "$pkg"

if [[ "$upload" == "1" ]]; then
  api_key="${TAVU_ASC_API_KEY_ID:-}"
  api_issuer="${TAVU_ASC_API_ISSUER_ID:-}"
  [[ -n "$api_key" && -n "$api_issuer" ]] \
    || fail "upload requires TAVU_ASC_API_KEY_ID and TAVU_ASC_API_ISSUER_ID"
  xcrun altool --validate-app "$pkg" --apiKey "$api_key" --apiIssuer "$api_issuer"
  xcrun altool --upload-app --file "$pkg" --apiKey "$api_key" --apiIssuer "$api_issuer"
fi

printf '%s\n' "$pkg"
