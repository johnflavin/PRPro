#!/bin/bash
# Creates a self-signed code-signing identity in the login keychain. build.sh signs with it, so every
# build keeps the same identity and the keychain doesn't ask for access again after each rebuild.
# Usage: scripts/make-signing-identity.sh
set -euo pipefail

NAME="PRPro Local Signing"
if security find-certificate -c "$NAME" >/dev/null 2>&1; then
    echo "\"$NAME\" is already in the keychain."
    exit 0
fi

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT

cat > "$dir/cert.conf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

# The system's LibreSSL writes PKCS#12 files that `security import` can read.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$dir/cert.conf" \
    -keyout "$dir/key.pem" -out "$dir/cert.pem" 2>/dev/null
password=$(uuidgen)
/usr/bin/openssl pkcs12 -export -inkey "$dir/key.pem" -in "$dir/cert.pem" -name "$NAME" \
    -out "$dir/identity.p12" -passout "pass:$password"
security import "$dir/identity.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
    -P "$password" -T /usr/bin/codesign >/dev/null
echo "Added \"$NAME\" to the login keychain."
