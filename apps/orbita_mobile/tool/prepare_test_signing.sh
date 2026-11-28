#!/usr/bin/env bash
set -euo pipefail
umask 077

destination=${1:?Keystore destination required}
: "${ORBITA_TEST_KEYSTORE_B64:?Missing ORBITA_TEST_KEYSTORE_B64}"
: "${ORBITA_TEST_STORE_PASSWORD:?Missing ORBITA_TEST_STORE_PASSWORD}"
: "${ORBITA_TEST_KEY_PASSWORD:?Missing ORBITA_TEST_KEY_PASSWORD}"

expected=$(<"$(dirname -- "${BASH_SOURCE[0]}")/../android/test-signing-cert.sha256")
[[ "$expected" =~ ^[0-9a-f]{64}$ ]] || { echo 'Invalid test certificate fingerprint' >&2; exit 1; }

temporary=$(mktemp -- "${destination}.XXXXXX")
trap 'rm -f -- "$temporary"' EXIT
printf '%s' "$ORBITA_TEST_KEYSTORE_B64" | base64 --decode > "$temporary"

fingerprint=$(keytool -exportcert -alias orbita-test -storetype JKS -keystore "$temporary" \
    -storepass:env ORBITA_TEST_STORE_PASSWORD 2>/dev/null | sha256sum | cut -d ' ' -f 1) || {
    echo 'Unable to read the Orbita test certificate' >&2
    exit 1
}
[[ "$fingerprint" == "$expected" ]] || { echo 'Unexpected Orbita test certificate' >&2; exit 1; }

# Sign a certificate request to check that the private-key password works.
keytool -certreq -alias orbita-test -storetype JKS -keystore "$temporary" \
    -storepass:env ORBITA_TEST_STORE_PASSWORD -keypass:env ORBITA_TEST_KEY_PASSWORD >/dev/null 2>&1 || {
    echo 'Unable to open the Orbita test private key' >&2
    exit 1
}
mv -- "$temporary" "$destination"
printf 'Orbita test signing certificate SHA-256 %s\n' "$fingerprint"
