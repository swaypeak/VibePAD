#!/usr/bin/env bash
# ensure_local_signer.sh — VP-4: persistent code-signing identity so macOS TCC permissions
# (System Audio Recording, Microphone) survive rebuilds.
#
#   --check   Report the resolved signing identity (never modifies the keychain).
#   --ensure  Create/import the persistent "VibePAD Local Signer" cert if no real identity exists.
#
# Idempotent. Never fails fatally: on any problem it reports an ad-hoc fallback and exits 0.
set -uo pipefail

MODE="${1:---check}"
LOCAL_NAME="VibePAD Local Signer"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

find_identity() {
    local out
    out="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    local pat
    for pat in "Developer ID Application" "Apple Development" "$LOCAL_NAME"; do
        local line
        line="$(printf '%s\n' "$out" | grep -F "$pat" | head -n 1 || true)"
        if [[ -n "$line" ]]; then
            printf '%s\n' "$line" | sed -E 's/^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-F]+)[[:space:]]+"(.*)".*$/\1|\2/'
            return 0
        fi
    done
    return 1
}

create_local_signer() {
    local tmp
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' RETURN
    cat > "$tmp/openssl.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = ${LOCAL_NAME}
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
    if ! openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
        -keyout "$tmp/key.pem" -out "$tmp/cert.pem" -config "$tmp/openssl.cnf" >/dev/null 2>&1; then
        return 1
    fi
    local pass="vibepad-local-signer"
    if ! openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
        -out "$tmp/id.p12" -passout "pass:${pass}" >/dev/null 2>&1; then
        return 1
    fi
    security import "$tmp/id.p12" -k "$KEYCHAIN" -P "$pass" -T /usr/bin/codesign >/dev/null 2>&1 || return 1
    security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$tmp/cert.pem" >/dev/null 2>&1 || true
    return 0
}

case "$MODE" in
    --check)
        if ident="$(find_identity)"; then
            echo "signing identity: ${ident#*|} (${ident%%|*})"
        else
            echo "signing identity: ad-hoc fallback (no Developer ID / Apple Development / ${LOCAL_NAME} found)"
        fi
        exit 0
        ;;
    --ensure)
        if ident="$(find_identity)"; then
            echo "signing identity ready: ${ident#*|}"
            exit 0
        fi
        if create_local_signer && ident="$(find_identity)"; then
            echo "created persistent signing identity: ${ident#*|}"
        else
            echo "could not create ${LOCAL_NAME} (keychain locked or unavailable); using ad-hoc fallback"
        fi
        exit 0
        ;;
    *)
        echo "usage: $0 [--check|--ensure]" >&2
        exit 2
        ;;
esac
