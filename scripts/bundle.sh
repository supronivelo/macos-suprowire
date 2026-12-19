#!/bin/bash
# Build SuproWire.app as a universal binary and zip it into dist/.
#
#   SIGN_IDENTITY   codesign identity ("Developer ID Application: …"). Default: ad-hoc.
#   SIGN_KEYCHAIN   keychain that holds SIGN_IDENTITY. Default: the search list.
#   NOTARY_PROFILE  notarytool keychain profile. When set, the zip is notarized and stapled.
#   NOTARY_KEYCHAIN keychain that holds NOTARY_PROFILE. Default: the login keychain.
#   ARCHS           architectures to build. Default: "arm64 x86_64".
set -euo pipefail

cd "$(dirname "$0")/.."
root=$(pwd)
version=$(tr -d '[:space:]' < VERSION)
archs=${ARCHS:-"arm64 x86_64"}
dist="$root/dist"
app="$dist/SuproWire.app"
zip="$dist/SuproWire-$version.zip"

arch_flags=()
for arch in $archs; do arch_flags+=(--arch "$arch"); done

swift build -c release --product SuproWireMenu "${arch_flags[@]}"
bin_dir=$(swift build -c release --product SuproWireMenu "${arch_flags[@]}" --show-bin-path)

rm -rf "$app" "$zip"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/i18n" "$app/Contents/Resources/icons"
cp "$bin_dir/SuproWireMenu" "$app/Contents/MacOS/SuproWire"
cp Sources/SuproWireKit/Resources/i18n/*.json "$app/Contents/Resources/i18n/"
cp Sources/SuproWireMenu/Resources/suprowire.png "$app/Contents/Resources/"
cp Sources/SuproWireMenu/Resources/icons/*.svg "$app/Contents/Resources/icons/"
cp LICENSE NOTICE "$app/Contents/Resources/"

iconset=$(mktemp -d)/AppIcon.iconset
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
  sips -z $size $size Sources/SuproWireMenu/Resources/suprowire.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  if [ $double -le 512 ]; then
    sips -z $double $double Sources/SuproWireMenu/Resources/suprowire.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
  fi
done
cp Sources/SuproWireMenu/Resources/suprowire.png "$iconset/icon_512x512@2x.png"
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
rm -rf "$(dirname "$iconset")"

sed "s/@VERSION@/$version/g" Packaging/Info.plist > "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist" >/dev/null

identity=${SIGN_IDENTITY:--}
sign_flags=(--force --sign "$identity" --entitlements Packaging/SuproWire.entitlements)
if [ "$identity" != "-" ]; then sign_flags+=(--options runtime --timestamp); fi
if [ -n "${SIGN_KEYCHAIN:-}" ]; then sign_flags+=(--keychain "$SIGN_KEYCHAIN"); fi
codesign "${sign_flags[@]}" "$app"
codesign --verify --strict "$app"

ditto -c -k --keepParent "$app" "$zip"

if [ -n "${NOTARY_PROFILE:-}" ]; then
  if [ "$identity" = "-" ]; then
    echo "Notarization needs SIGN_IDENTITY (a Developer ID Application certificate)." >&2
    exit 1
  fi
  notary_flags=(--keychain-profile "$NOTARY_PROFILE")
  if [ -n "${NOTARY_KEYCHAIN:-}" ]; then notary_flags+=(--keychain "$NOTARY_KEYCHAIN"); fi
  # notarytool exits 0 for a rejected submission, so check its status.
  result=$(xcrun notarytool submit "$zip" "${notary_flags[@]}" --wait --output-format json)
  echo "$result"
  status=$(printf '%s' "$result" | plutil -extract status raw -o - -)
  if [ "$status" != "Accepted" ]; then
    id=$(printf '%s' "$result" | plutil -extract id raw -o - -)
    xcrun notarytool log "$id" "${notary_flags[@]}" >&2 || true
    echo "Notarization status: $status" >&2
    exit 1
  fi
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  spctl --assess --type execute -vv "$app"
  rm -f "$zip"
  ditto -c -k --keepParent "$app" "$zip"
fi

(cd "$dist" && shasum -a 256 "$(basename "$zip")" > SHA256SUMS)

lipo -info "$app/Contents/MacOS/SuproWire"
echo "$zip"
