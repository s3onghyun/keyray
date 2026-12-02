#!/bin/sh
# Build the Mac App Store package. Reuses scripts/bundle.sh (universal binary, Hardened
# Runtime) with the Apple Distribution identity, Resources/Keyray-AppStore.entitlements,
# and an embedded provisioning profile, then wraps the app with productbuild.
# Does not notarize. scripts/release.sh (Developer ID, DMG/zip, Homebrew) is unchanged.
#
#   PROFILE              provisioning profile to embed (default: the first profile whose
#                        application-identifier is $TEAM_ID.$BUNDLE_IDENTIFIER)
#   SIGN_IDENTITY        default "Apple Distribution: Seonghyun Hong ($TEAM_ID)"
#   INSTALLER_IDENTITY   default "3rd Party Mac Developer Installer: Seonghyun Hong ($TEAM_ID)"
#   TEAM_ID              default 9Z598JT4VP
#   BUNDLE_IDENTIFIER    default com.s3onghyun.keyray
#   SIGN_KEYCHAIN        keychain that holds SIGN_IDENTITY. When unset, a temporary
#                        keychain is built from ~/.local/share/apple-devid/mas/app.key
#                        and distribution.cer so codesign does not prompt.
#   INSTALLER_KEYCHAIN   keychain that holds INSTALLER_IDENTITY. When unset, the same
#                        temporary keychain gets installer.key and mac_installer.cer.
#                        The temporary keychain is removed on exit.
#   UPLOAD=1             altool --validate-app, then --upload-app. Reads ASC_KEY_ID,
#                        ASC_ISSUER_ID, and ASC_KEY_PATH. When those are unset, sources
#                        ~/.local/share/apple-devid/asc-app-manager.env if it exists.
#                        Never prints a secret.
#   SDKROOT, SWIFT_BUILD_FLAGS, ARCHS (default universal) are passed to scripts/bundle.sh.
#
# Output: build/Keyray.app and build/Keyray-<version>-appstore.pkg.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
version=$(tr -d '\r\n' < "$root/VERSION")
team=${TEAM_ID:-9Z598JT4VP}
bundle_identifier=${BUNDLE_IDENTIFIER:-com.s3onghyun.keyray}
app_id="$team.$bundle_identifier"
sign_identity=${SIGN_IDENTITY:-"Apple Distribution: Seonghyun Hong ($team)"}
installer_identity=${INSTALLER_IDENTITY:-"3rd Party Mac Developer Installer: Seonghyun Hong ($team)"}
devid=$HOME/.local/share/apple-devid

find_profile() {
  for dir in \
    "$HOME/Library/MobileDevice/Provisioning Profiles" \
    "$devid/mas" \
    "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
  do
    [ -d "$dir" ] || continue
    for f in "$dir"/*; do
      case $f in
        *.mobileprovision|*.provisionprofile) ;;
        *) continue ;;
      esac
      id=$(security cms -D -i "$f" 2>/dev/null | plutil -extract Entitlements.application-identifier raw -o - - 2>/dev/null || true)
      if [ "$id" = "$app_id" ]; then
        printf '%s\n' "$f"
        return 0
      fi
    done
  done
  return 1
}

profile=${PROFILE:-}
if [ -z "$profile" ]; then
  profile=$(find_profile) || {
    echo "set PROFILE to a Mac App Store provisioning profile for $app_id" >&2
    exit 1
  }
fi
[ -f "$profile" ] || { echo "PROFILE not found: $profile" >&2; exit 1; }

work=$(mktemp -d "${TMPDIR:-/tmp}/keyray-appstore.XXXXXX")
sign_keychain=${SIGN_KEYCHAIN:-}
installer_keychain=${INSTALLER_KEYCHAIN:-}
made_keychain=""
cleanup() {
  if [ -n "$made_keychain" ]; then
    security delete-keychain "$made_keychain" >/dev/null 2>&1 || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

import_identity() {
  key=$1
  cer=$2
  name=$3
  pem=$work/one.pem
  p12=$work/one.p12
  openssl pkey -in "$key" -noout >/dev/null 2>"$work/pkey.err" || {
    echo "private key is encrypted or unreadable: $key" >&2
    echo "set SIGN_KEYCHAIN and INSTALLER_KEYCHAIN to unlocked keychains that already hold the identities" >&2
    exit 1
  }
  if ! openssl x509 -inform DER -in "$cer" -out "$pem" 2>/dev/null; then
    openssl x509 -inform PEM -in "$cer" -out "$pem"
  fi
  openssl pkcs12 -export -inkey "$key" -in "$pem" -out "$p12" -passout "pass:$pass" -name "$name" >/dev/null
  security import "$p12" -k "$made_keychain" -P "$pass" -f pkcs12 -A \
    -T /usr/bin/codesign -T /usr/bin/productbuild -T /usr/bin/productsign >/dev/null
  rm -f "$pem" "$p12"
}

if [ -z "$sign_keychain" ] || [ -z "$installer_keychain" ]; then
  pass=$(openssl rand -hex 16)
  made_keychain=$work/mas.keychain-db
  security create-keychain -p "$pass" "$made_keychain"
  security set-keychain-settings "$made_keychain"
  security unlock-keychain -p "$pass" "$made_keychain"
  if [ -z "$sign_keychain" ]; then
    [ -f "$devid/mas/app.key" ] && [ -f "$devid/mas/distribution.cer" ] || {
      echo "set SIGN_KEYCHAIN, or provide $devid/mas/app.key and distribution.cer" >&2
      exit 1
    }
    import_identity "$devid/mas/app.key" "$devid/mas/distribution.cer" "$sign_identity"
    sign_keychain=$made_keychain
  fi
  if [ -z "$installer_keychain" ]; then
    [ -f "$devid/mas/installer.key" ] && [ -f "$devid/mas/mac_installer.cer" ] || {
      echo "set INSTALLER_KEYCHAIN, or provide $devid/mas/installer.key and mac_installer.cer" >&2
      exit 1
    }
    import_identity "$devid/mas/installer.key" "$devid/mas/mac_installer.cer" "$installer_identity"
    installer_keychain=$made_keychain
  fi
  security find-certificate -a -c "Apple Worldwide Developer Relations Certification Authority" -p \
    /Library/Keychains/System.keychain > "$work/wwdr.pem" 2>/dev/null || true
  if grep -q "BEGIN CERTIFICATE" "$work/wwdr.pem" 2>/dev/null; then
    security import "$work/wwdr.pem" -k "$made_keychain" -f pemseq -A >/dev/null 2>&1 || \
      security import "$work/wwdr.pem" -k "$made_keychain" -A >/dev/null 2>&1 || true
  fi
  security set-key-partition-list -S apple-tool:,apple:,codesign:,productbuild: -s -k "$pass" "$made_keychain" >/dev/null
fi

ARCHS=${ARCHS:-universal} \
  SIGN_IDENTITY="$sign_identity" \
  SIGN_KEYCHAIN="$sign_keychain" \
  ENTITLEMENTS="$root/Resources/Keyray-AppStore.entitlements" \
  PROVISION_PROFILE="$profile" \
  BUNDLE_IDENTIFIER="$bundle_identifier" \
  "$root/scripts/bundle.sh"

app="$root/build/Keyray.app"
codesign --verify --strict --verbose=2 "$app"
signed_team=$(codesign -dv "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')
[ "$signed_team" = "$team" ] || { echo "signed by team '$signed_team', expected $team" >&2; exit 1; }
# plutil treats "." as a key path separator, so it cannot read this entitlement name.
ent_xml=$(codesign -d --entitlements :- "$app" 2>/dev/null || true)
ident=$(printf '%s' "$ent_xml" | sed -n 's/.*<key>com\.apple\.application-identifier<\/key><string>\([^<]*\)<\/string>.*/\1/p')
[ "$ident" = "$app_id" ] || { echo "application-identifier is '$ident', expected $app_id" >&2; exit 1; }

pkg="$root/build/Keyray-$version-appstore.pkg"
rm -f "$pkg"
if [ -n "$installer_keychain" ]; then
  productbuild --component "$app" /Applications \
    --sign "$installer_identity" --keychain "$installer_keychain" --timestamp "$pkg"
else
  productbuild --component "$app" /Applications \
    --sign "$installer_identity" --timestamp "$pkg"
fi
pkgutil --check-signature "$pkg"

if [ "${UPLOAD:-}" = 1 ]; then
  if [ -z "${ASC_KEY_ID:-}" ] && [ -f "$devid/asc-app-manager.env" ]; then
    set -a
    # shellcheck disable=SC1091
    . "$devid/asc-app-manager.env"
    set +a
  fi
  : "${ASC_KEY_ID:?set ASC_KEY_ID or UPLOAD=0}"
  : "${ASC_ISSUER_ID:?set ASC_ISSUER_ID}"
  key_path=${ASC_KEY_PATH:-$devid/AuthKey_$ASC_KEY_ID.p8}
  [ -f "$key_path" ] || { echo "API key .p8 not found" >&2; exit 1; }
  key_dir=$HOME/.appstoreconnect/private_keys
  mkdir -p "$key_dir"
  dest=$key_dir/AuthKey_$ASC_KEY_ID.p8
  if [ ! -e "$dest" ] || [ -L "$dest" ]; then
    ln -sfn "$key_path" "$dest"
  fi
  echo "validating $pkg"
  xcrun altool --validate-app -f "$pkg" -t macos --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
  echo "uploading $pkg"
  xcrun altool --upload-app -f "$pkg" -t macos --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
fi

printf '%s\n%s\n' "$app" "$pkg"
