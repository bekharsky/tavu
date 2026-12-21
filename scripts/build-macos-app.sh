#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
package_dir="$repo_root/apps/macos"
read -r default_version < "$repo_root/VERSION"
"$repo_root/scripts/build-tavu-core.sh"
edition="${TAVU_EDITION:-community}"
if [[ "${TAVU_DISTRIBUTION:-local}" == app-store ]]; then edition=store; fi
swift_flags=()
case "$edition" in
  store) swift_flags=(-Xswiftc -DTAVU_STORE); bundle_id=com.kharion.razvorot ;;
  community) bundle_id=com.kharion.tavu.community ;;
  *) echo "Use TAVU_EDITION=community or store" >&2; exit 1 ;;
esac
product_dir="$repo_root/dist/macos/$edition"
app_dir="$product_dir/Tavu.app"
contents_dir="$app_dir/Contents"
model_name="paraphrase-multilingual-MiniLM-L12-v2"
model_source="$repo_root/data/macos/models/$model_name"
signing_identity="${TAVU_CODESIGN_IDENTITY:--}"
distribution="${TAVU_DISTRIBUTION:-local}"
provisioning_profile="${TAVU_PROVISIONING_PROFILE:-}"
app_store_entitlements="${TAVU_APP_STORE_ENTITLEMENTS:-$package_dir/Resources/TavuAppStore.entitlements}"

case "$distribution" in
  local|developer-id|app-store) ;;
  *) printf 'Unsupported TAVU_DISTRIBUTION: %s\n' "$distribution" >&2; exit 1 ;;
esac
if [[ "$distribution" == "app-store" && ( "$signing_identity" == "-" || ! -s "$provisioning_profile" ) ]]; then
  printf 'App Store builds require TAVU_CODESIGN_IDENTITY and TAVU_PROVISIONING_PROFILE.\n' >&2
  exit 1
fi

model_files=(
  "$model_source/config.json"
  "$model_source/model.safetensors"
  "$model_source/tokenizer.json"
  "$model_source/tokenizer_config.json"
  "$model_source/README.md"
  "$model_source/1_Pooling/config.json"
)
model_missing=0
for model_file in "${model_files[@]}"; do
  [[ -s "$model_file" ]] || model_missing=1
done
if [[ "$model_missing" == "1" ]]; then
  "$repo_root/scripts/fetch-macos-models.sh"
fi
if ! xcrun -sdk macosx metal --version >/dev/null 2>&1; then
  printf 'Installing the Xcode Metal Toolchain…\n'
  xcodebuild -downloadComponent MetalToolchain
fi
swift build -c release --package-path "$package_dir" ${swift_flags[@]+"${swift_flags[@]}"}
binary_dir="$(swift build -c release --show-bin-path --package-path "$package_dir")"
metallib="$repo_root/data/macos/mlx/default.metallib"
for built_metallib in \
  "$binary_dir/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" \
  "$binary_dir/mlx-swift_Cmlx.bundle/default.metallib"; do
  if [[ -s "$built_metallib" ]]; then
    metallib="$built_metallib"
    break
  fi
done
if [[ ! -s "$metallib" ]]; then
  "$repo_root/scripts/build-macos-mlx-metallib.sh" "$metallib"
fi

if [[ -d "$app_dir" ]]; then
  rm -rf "$app_dir"
fi
mkdir -p "$contents_dir/MacOS" "$contents_dir/Resources"
cp "$binary_dir/Tavu" "$contents_dir/MacOS/Tavu"
cp "$metallib" "$contents_dir/MacOS/mlx.metallib"
cp "$package_dir/Resources/Info.plist" "$contents_dir/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable Tavu" "$contents_dir/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${TAVU_BUNDLE_ID:-$bundle_id}" "$contents_dir/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName Tavu" "$contents_dir/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${TAVU_MARKETING_VERSION:-$default_version}" "$contents_dir/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${TAVU_BUILD_NUMBER:-12}" "$contents_dir/Info.plist"
/usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion ${TAVU_DEPLOYMENT_TARGET:-15.0}" "$contents_dir/Info.plist"
"$repo_root/scripts/install-macos-app-resources.sh" "$contents_dir/Resources"

if [[ "$distribution" == "app-store" ]]; then
  cp "$provisioning_profile" "$contents_dir/embedded.provisionprofile"
  # Copied resources may carry quarantine attributes rejected by App Store Connect.
  xattr -cr "$app_dir"
  codesign --force --timestamp --sign "$signing_identity" "$contents_dir/MacOS/mlx.metallib"
  codesign --force --timestamp --entitlements "$app_store_entitlements" \
    --sign "$signing_identity" "$contents_dir/MacOS/Tavu"
  codesign --force --timestamp --entitlements "$app_store_entitlements" \
    --sign "$signing_identity" "$app_dir"
  codesign --verify --deep --strict --verbose=2 "$app_dir"
elif [[ "$signing_identity" == "-" ]]; then
  codesign --force --sign - "$contents_dir/MacOS/mlx.metallib"
  codesign --force --sign - "$contents_dir/MacOS/Tavu"
  codesign --force --sign - "$app_dir"
else
  codesign --force --timestamp --sign "$signing_identity" "$contents_dir/MacOS/mlx.metallib"
  codesign --force --timestamp --options runtime --entitlements "$package_dir/Resources/Tavu.entitlements" \
    --sign "$signing_identity" "$contents_dir/MacOS/Tavu"
  codesign --force --timestamp --options runtime --entitlements "$package_dir/Resources/Tavu.entitlements" \
    --sign "$signing_identity" "$app_dir"
  codesign --verify --deep --strict --verbose=2 "$app_dir"
fi
printf '%s\n' "$app_dir"
