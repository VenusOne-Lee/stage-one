#!/usr/bin/env bash
# Stage One's stable signing identity, "Stage One Self-Signed".
#
# Why: macOS remembers Accessibility and Screen Recording by the app's code signature. An ad-hoc
# signature changes with every build, so each update looked like a new app: the switch in
# Privacy & Security stayed on, but macOS refused every call. A self-signed certificate that is
# reused for every build keeps the signature's designated requirement the same
# (identifier + certificate), so permissions survive updates. A Developer ID does the same and
# also passes Gatekeeper; this is the free stand-in until there is one.
#
#   scripts/signing-cert.sh create [DIR]   make a new key + certificate, export DIR/stage-one-signing.p12
#                                          (default DIR: a new temp dir) and print its password.
#                                          Run once; keep the .p12 safe. Every build must use the same one.
#   scripts/signing-cert.sh install P12 PASSWORD
#                                          add it to the login keychain, so local scripts/build-app.sh uses it.
#   scripts/signing-cert.sh import         CI: import STAGEONE_SIGNING_P12 (base64) with STAGEONE_SIGNING_PASSWORD
#                                          into a temporary keychain and write SIGN_IDENTITY and
#                                          SIGNING_KEYCHAIN to $GITHUB_ENV.
#   scripts/signing-cert.sh find [KEYCHAIN]
#                                          print the SHA-1 of the identity if a keychain has it.
set -euo pipefail

NAME="Stage One Self-Signed"

find_identity() {
    # Not -v: a self-signed certificate isn't trusted, but codesign signs with it all the same.
    security find-identity -p codesigning ${1:+"$1"} 2>/dev/null \
        | awk -v n="\"$NAME\"" 'index($0, n) { print $2; exit }'
}

case "${1:-}" in
create)
    DIR="${2:-$(mktemp -d)}"
    mkdir -p "$DIR"
    PASSWORD="$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-24)"
    cat > "$DIR/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
O = Stage One
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
CNF
    openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -sha256 \
        -config "$DIR/cert.cnf" -keyout "$DIR/key.pem" -out "$DIR/cert.pem"
    legacy=()
    # OpenSSL 3 defaults to ciphers that `security import` can't read.
    if openssl pkcs12 -help 2>&1 | grep -q -- '-legacy'; then legacy=(-legacy); fi
    openssl pkcs12 -export ${legacy[@]+"${legacy[@]}"} -name "$NAME" -inkey "$DIR/key.pem" -in "$DIR/cert.pem" \
        -out "$DIR/stage-one-signing.p12" -passout "pass:$PASSWORD"
    rm -f "$DIR/key.pem" "$DIR/cert.cnf"
    echo "Created $DIR/stage-one-signing.p12"
    echo "Password: $PASSWORD"
    echo "For CI, set repository secrets STAGEONE_SIGNING_P12 (base64 of the .p12) and STAGEONE_SIGNING_PASSWORD:"
    echo "  base64 -i \"$DIR/stage-one-signing.p12\" | gh secret set STAGEONE_SIGNING_P12"
    echo "  gh secret set STAGEONE_SIGNING_PASSWORD --body '$PASSWORD'"
    ;;
install)
    P12="${2:?usage: signing-cert.sh install P12 PASSWORD}"
    PASSWORD="${3:?usage: signing-cert.sh install P12 PASSWORD}"
    security import "$P12" -P "$PASSWORD" -k "$HOME/Library/Keychains/login.keychain-db" \
        -T /usr/bin/codesign -f pkcs12
    find_identity
    ;;
import)
    : "${STAGEONE_SIGNING_P12:?}" "${STAGEONE_SIGNING_PASSWORD:?}" "${RUNNER_TEMP:?}"
    KEYCHAIN="$RUNNER_TEMP/stage-one-signing.keychain-db"
    KEYCHAIN_PASSWORD="$(openssl rand -base64 24)"
    echo "$STAGEONE_SIGNING_P12" | base64 --decode > "$RUNNER_TEMP/stage-one-signing.p12"
    security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
    security set-keychain-settings -lut 21600 "$KEYCHAIN"
    security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
    security import "$RUNNER_TEMP/stage-one-signing.p12" -P "$STAGEONE_SIGNING_PASSWORD" -A -f pkcs12 -k "$KEYCHAIN"
    rm -f "$RUNNER_TEMP/stage-one-signing.p12"
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" > /dev/null
    security list-keychains -d user -s "$KEYCHAIN" $(security list-keychains -d user | tr -d '"')
    HASH="$(find_identity "$KEYCHAIN")"
    if [ -z "$HASH" ]; then echo "error: no \"$NAME\" identity in STAGEONE_SIGNING_P12" >&2; exit 1; fi
    echo "Signing with $NAME ($HASH)"
    echo "SIGN_IDENTITY=$HASH" >> "$GITHUB_ENV"
    echo "SIGNING_KEYCHAIN=$KEYCHAIN" >> "$GITHUB_ENV"
    ;;
find)
    find_identity "${2:-}"
    ;;
*)
    sed -n '2,24p' "$0"
    exit 2
    ;;
esac
