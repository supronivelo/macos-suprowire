#!/bin/bash
# Check the release credentials locally, then store them as secrets of the
# macos-release environment on GitHub. Run it yourself; it prompts for the
# P12 password and never prints a secret.
#
#   scripts/set-release-secrets.sh <certificate.p12> <AuthKey_KEYID.p8> <issuer-id>
#
# certificate.p12  the Developer ID Application certificate and its private
#                  key, exported from Keychain Access with a password.
# AuthKey_*.p8     an App Store Connect API key (Developer role) for notarytool.
# issuer-id        the Issuer ID shown above the keys in App Store Connect.
set -euo pipefail

repo=supronivelo/macos-suprowire
environment=macos-release
identity='Developer ID Application: Supro Nivelo s.r.o. (A2A543D72R)'

if [ $# -ne 3 ]; then
  sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
fi
certificate=$1
key=$2
issuer=$3
key_id=$(basename "$key" .p8)
key_id=${key_id#AuthKey_}
test -f "$certificate" || { echo "No such file: $certificate" >&2; exit 1; }
test -f "$key" || { echo "No such file: $key" >&2; exit 1; }

read -r -s -p "P12 password: " password
echo

umask 077
work=$(mktemp -d)
keychain="$work/check.keychain-db"
cleanup() {
  security delete-keychain "$keychain" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

echo "Checking the certificate…"
keychain_password=$(openssl rand -hex 32)
security create-keychain -p "$keychain_password" "$keychain"
security import "$certificate" -k "$keychain" -f pkcs12 -P "$password" >/dev/null
identities=$(security find-identity -v -p codesigning "$keychain")
if ! grep -qF "\"$identity\"" <<<"$identities"; then
  echo "The P12 does not hold \"$identity\" with its private key." >&2
  exit 1
fi
if [ "$(grep -c '^ *[0-9])' <<<"$identities")" -ne 1 ]; then
  echo "The P12 holds more than one identity. Export only the Developer ID Application one." >&2
  exit 1
fi

echo "Checking the notarization key…"
xcrun notarytool history --key "$key" --key-id "$key_id" --issuer "$issuer" >/dev/null

echo "Storing secrets in the $environment environment of $repo…"
base64 -i "$certificate" | gh secret set MACOS_CERTIFICATE_P12_BASE64 -R "$repo" -e "$environment"
printf '%s' "$password" | gh secret set MACOS_CERTIFICATE_PASSWORD -R "$repo" -e "$environment"
gh secret set APPLE_API_KEY_P8 -R "$repo" -e "$environment" < "$key"
printf '%s' "$key_id" | gh secret set APPLE_API_KEY_ID -R "$repo" -e "$environment"
printf '%s' "$issuer" | gh secret set APPLE_API_ISSUER -R "$repo" -e "$environment"
gh secret list -R "$repo" -e "$environment"
echo "Done. Delete $certificate and $key once you have a safe copy."
