#!/bin/sh
# Build build/Keyray.app: release binary, Info.plist (LSUIElement menu-bar app), App Sandbox plus
# read access to files the user picks, signed with the Hardened Runtime (--options runtime) so
# both are really active.
#
#   SIGN_IDENTITY      codesign identity (default "-", ad hoc); a real identity also gets a secure
#                      timestamp (notarization needs one). scripts/release.sh sets it.
#   SIGN_KEYCHAIN      keychain that holds SIGN_IDENTITY (default: the search list)
#   ENTITLEMENTS       entitlements plist (default Resources/Keyray.entitlements).
#                      scripts/appstore.sh points this at Resources/Keyray-AppStore.entitlements.
#   PROVISION_PROFILE  if set, copied to Contents/embedded.provisionprofile before signing
#   BUNDLE_IDENTIFIER  bundle id (default com.s3onghyun.keyray)
#   ARCHS              arm64 (default), x86_64 or universal
#   SWIFT_BUILD_FLAGS  extra `swift build` flags, e.g. "--build-system native"
#
# With Command Line Tools 27.2 and no Xcode:
#   SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk SWIFT_BUILD_FLAGS="--build-system native" scripts/bundle.sh
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
version=$(tr -d '\r\n' < "$root/VERSION")
build=$(git -C "$root" rev-list --count HEAD 2>/dev/null || echo 1)
bundle_identifier=${BUNDLE_IDENTIFIER:-com.s3onghyun.keyray}
sign_identity=${SIGN_IDENTITY:--}
out="$root/build"
app="$out/Keyray.app"

case ${ARCHS:-arm64} in
  universal) architectures="arm64 x86_64" ;;
  arm64|x86_64) architectures=${ARCHS:-arm64} ;;
  *) echo "ARCHS must be arm64, x86_64, or universal" >&2; exit 2 ;;
esac

bins=""
for architecture in $architectures; do
  scratch="$root/.build/$architecture-release"
  swift build --package-path "$root" --scratch-path "$scratch" -c release \
    --triple "$architecture-apple-macosx14.0" --product Keyray ${SWIFT_BUILD_FLAGS:-}
  bin_path=$(swift build --package-path "$root" --scratch-path "$scratch" -c release \
    --triple "$architecture-apple-macosx14.0" --show-bin-path ${SWIFT_BUILD_FLAGS:-})
  bins="$bins $bin_path/Keyray"
done

set -- $bins
mkdir -p "$out"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
if [ "$#" -eq 1 ]; then
  cp "$1" "$app/Contents/MacOS/Keyray"
else
  lipo -create "$@" -output "$app/Contents/MacOS/Keyray"
fi
cp "$root/Resources/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
cp -R "$root/Resources/"*.lproj "$app/Contents/Resources/"

sdk=${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}
sdk_version=$(plutil -extract ProductVersion raw "$sdk/System/Library/CoreServices/SystemVersion.plist")
sdk_build=$(plutil -extract ProductBuildVersion raw "$sdk/System/Library/CoreServices/SystemVersion.plist")

# Xcode writes DTXcode as major*100 + minor*10 (16.4 -> 1640, 27.2 -> 2720). Absent when
# xcodebuild is not available; App Store upload validation wants these keys when it can get them.
xcode_version_text=$(xcodebuild -version 2>/dev/null || true)
xcode_marketing=$(printf '%s\n' "$xcode_version_text" | awk 'NR==1 { print $2 }')
xcode_build=$(printf '%s\n' "$xcode_version_text" | awk 'NR==2 { print $3 }')
dtx_plist=""
case $xcode_marketing in
  *.*)
    major=${xcode_marketing%%.*}
    rest=${xcode_marketing#*.}
    minor=${rest%%.*}
    case $major$minor in
      *[!0-9]*) ;;
      *)
        dtx=$((major * 100 + minor * 10))
        dtx_plist="  <key>DTXcode</key><string>$dtx</string>
  <key>DTXcodeBuild</key><string>$xcode_build</string>
"
        ;;
    esac
    ;;
esac

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$bundle_identifier</string>
  <key>CFBundleName</key><string>Keyray</string>
  <key>CFBundleDisplayName</key><string>Keyray</string>
  <key>CFBundleExecutable</key><string>Keyray</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLName</key><string>$bundle_identifier</string>
    <key>CFBundleURLSchemes</key><array><string>keyray</string></array>
  </dict></array>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build</string>
  <key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
  <key>DTPlatformName</key><string>macosx</string>
  <key>DTPlatformVersion</key><string>$sdk_version</string>
  <key>DTSDKName</key><string>macosx$sdk_version</string>
  <key>DTSDKBuild</key><string>$sdk_build</string>
$dtx_plist  <key>ITSAppUsesNonExemptEncryption</key><false/>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
plutil -lint "$app/Contents/Info.plist" >/dev/null

timestamp=--timestamp
[ "$sign_identity" = - ] && timestamp=--timestamp=none
entitlements=${ENTITLEMENTS:-$root/Resources/Keyray.entitlements}
if [ -n "${PROVISION_PROFILE:-}" ]; then
  cp "$PROVISION_PROFILE" "$app/Contents/embedded.provisionprofile"
fi
xattr -cr "$app"
codesign --force "$timestamp" --options runtime --sign "$sign_identity" \
  ${SIGN_KEYCHAIN:+--keychain "$SIGN_KEYCHAIN"} --entitlements "$entitlements" "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
