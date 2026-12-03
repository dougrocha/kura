#!/usr/bin/env bash
# Makes "Kura Local Signing", a self-signed code-signing certificate in the
# login keychain, once. bundle.sh signs with it when it exists. macOS ties the
# firewall's "accept incoming connections" and the Local Network permission to
# the signing identity: with an ad-hoc signature every build is a new app and
# asks again, while this certificate stays the same from build to build.
set -euo pipefail
name="Kura Local Signing"
keychain="$HOME/Library/Keychains/login.keychain-db"

if security find-certificate -c "$name" "$keychain" >/dev/null 2>&1; then
    echo "\"$name\" is already in your login keychain."
    exit 0
fi

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cat > "$dir/cert.conf" <<CONF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CONF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$dir/cert.conf" \
    -keyout "$dir/key.pem" -out "$dir/cert.pem" 2>/dev/null
pass=$(/usr/bin/openssl rand -hex 16)
/usr/bin/openssl pkcs12 -export -inkey "$dir/key.pem" -in "$dir/cert.pem" \
    -name "$name" -passout "pass:$pass" -out "$dir/identity.p12"
security import "$dir/identity.p12" -k "$keychain" -P "$pass" -T /usr/bin/codesign
echo "Added \"$name\" to your login keychain. The first build may ask to let codesign use it: choose Always Allow."
