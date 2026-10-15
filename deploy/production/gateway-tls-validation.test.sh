#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
LIB="$SCRIPT_DIR/lib.sh"
TEST_SERVER_NAME=gateway.test

test_root=$(mktemp -d)
cleanup() {
    rc=$?
    trap - EXIT INT TERM
    rm -rf -- "$test_root"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

openssl_quietly() {
    openssl "$@" >/dev/null 2>&1
}

create_leaf() {
    local stem=$1 serial=$2 days=$3
    openssl_quietly req -new -newkey rsa:2048 -nodes \
        -keyout "$test_root/$stem.key" \
        -out "$test_root/$stem.csr" \
        -subj "/CN=$TEST_SERVER_NAME"
    openssl_quietly x509 -req \
        -in "$test_root/$stem.csr" \
        -CA "$test_root/intermediate.crt" \
        -CAkey "$test_root/intermediate.key" \
        -set_serial "$serial" \
        -days "$days" \
        -sha256 \
        -extfile <(printf '%s\n' \
            '[server]' \
            'basicConstraints=critical,CA:FALSE' \
            'keyUsage=critical,digitalSignature,keyEncipherment' \
            'extendedKeyUsage=serverAuth' \
            "subjectAltName=DNS:$TEST_SERVER_NAME" \
            'subjectKeyIdentifier=hash' \
            'authorityKeyIdentifier=keyid,issuer') \
        -extensions server \
        -out "$test_root/$stem.crt"
    cp -- "$test_root/$stem.crt" "$test_root/$stem-fullchain.pem"
    cat -- "$test_root/intermediate.crt" >> "$test_root/$stem-fullchain.pem"
}

validate_material() (
    set -Eeuo pipefail
    # shellcheck source=lib.sh
    source "$LIB"
    export TLS_SERVER_NAME=$1
    validate_gateway_tls_material "$2" "$3" "$4" "$5"
)

normalize_and_validate_material() (
    set -Eeuo pipefail
    # shellcheck source=lib.sh
    source "$LIB"
    export TLS_SERVER_NAME=$1
    normalize_and_validate_gateway_tls_material \
        "$2" "$3" "$test_root/normalized-fullchain.pem" "$4" "$5"
)

expect_success() {
    local description=$1
    shift
    "$@" >/dev/null 2>&1 \
        || { printf 'expected success: %s\n' "$description" >&2; return 1; }
}

expect_failure() {
    local description=$1
    shift
    if "$@" >/dev/null 2>&1; then
        printf 'expected failure: %s\n' "$description" >&2
        return 1
    fi
}

openssl_quietly req -x509 -new -newkey rsa:2048 -nodes \
    -keyout "$test_root/root.key" \
    -out "$test_root/root.crt" \
    -subj '/CN=Gateway TLS Test Root' \
    -days 60 \
    -sha256 \
    -addext 'basicConstraints=critical,CA:TRUE,pathlen:1' \
    -addext 'keyUsage=critical,keyCertSign,cRLSign' \
    -addext 'subjectKeyIdentifier=hash'

openssl_quietly req -new -newkey rsa:2048 -nodes \
    -keyout "$test_root/intermediate.key" \
    -out "$test_root/intermediate.csr" \
    -subj '/CN=Gateway TLS Test Intermediate'
openssl_quietly x509 -req \
    -in "$test_root/intermediate.csr" \
    -CA "$test_root/root.crt" \
    -CAkey "$test_root/root.key" \
    -set_serial 2 \
    -days 45 \
    -sha256 \
    -extfile <(printf '%s\n' \
        '[intermediate]' \
        'basicConstraints=critical,CA:TRUE,pathlen:0' \
        'keyUsage=critical,keyCertSign,cRLSign' \
        'subjectKeyIdentifier=hash' \
        'authorityKeyIdentifier=keyid,issuer') \
    -extensions intermediate \
    -out "$test_root/intermediate.crt"

openssl_quietly req -x509 -new -newkey rsa:2048 -nodes \
    -keyout "$test_root/untrusted-root.key" \
    -out "$test_root/untrusted-root.crt" \
    -subj '/CN=Untrusted Gateway TLS Test Root' \
    -days 60 \
    -sha256 \
    -addext 'basicConstraints=critical,CA:TRUE' \
    -addext 'keyUsage=critical,keyCertSign,cRLSign'

create_leaf long-lived 3 30
create_leaf short-lived 4 2
sed 's/$/\r/' "$test_root/long-lived-fullchain.pem" > "$test_root/crlf-fullchain.pem"
openssl_quietly genpkey -algorithm RSA \
    -pkeyopt rsa_keygen_bits:2048 \
    -out "$test_root/mismatched.key"

cp -- "$test_root/long-lived.crt" "$test_root/missing-intermediate.pem"
printf '%s\n' \
    '-----BEGIN CERTIFICATE-----' \
    'not-a-certificate' \
    '-----END CERTIFICATE-----' \
    '-----BEGIN CERTIFICATE-----' \
    'still-not-a-certificate' \
    '-----END CERTIFICATE-----' > "$test_root/malformed-fullchain.pem"
printf '%s\n' 'not-a-private-key' > "$test_root/malformed.key"
ln -s -- "$test_root/long-lived-fullchain.pem" "$test_root/fullchain-link.pem"
ln -s -- "$test_root/long-lived.key" "$test_root/key-link.pem"

expect_success 'trusted chain and hostname' \
    validate_material "$TEST_SERVER_NAME" \
    "$test_root/long-lived-fullchain.pem" "$test_root/long-lived.key" \
    604800 "$test_root/root.crt"
expect_success 'CRLF certificate chain after installer normalization' \
    normalize_and_validate_material "$TEST_SERVER_NAME" \
    "$test_root/crlf-fullchain.pem" "$test_root/long-lived.key" \
    604800 "$test_root/root.crt"
expect_failure 'wrong hostname' \
    validate_material wrong.gateway.test \
    "$test_root/long-lived-fullchain.pem" "$test_root/long-lived.key" \
    604800 "$test_root/root.crt"
expect_success 'short-lived certificate with runtime validity policy' \
    validate_material "$TEST_SERVER_NAME" \
    "$test_root/short-lived-fullchain.pem" "$test_root/short-lived.key" \
    0 "$test_root/root.crt"
expect_failure 'short-lived certificate with seven-day install margin' \
    validate_material "$TEST_SERVER_NAME" \
    "$test_root/short-lived-fullchain.pem" "$test_root/short-lived.key" \
    604800 "$test_root/root.crt"
expect_failure 'mismatched private key' \
    validate_material "$TEST_SERVER_NAME" \
    "$test_root/long-lived-fullchain.pem" "$test_root/mismatched.key" \
    604800 "$test_root/root.crt"
expect_failure 'missing intermediate certificate' \
    validate_material "$TEST_SERVER_NAME" \
    "$test_root/missing-intermediate.pem" "$test_root/long-lived.key" \
    604800 "$test_root/root.crt"
expect_failure 'untrusted root certificate' \
    validate_material "$TEST_SERVER_NAME" \
    "$test_root/long-lived-fullchain.pem" "$test_root/long-lived.key" \
    604800 "$test_root/untrusted-root.crt"
expect_failure 'malformed certificate chain' \
    validate_material "$TEST_SERVER_NAME" \
    "$test_root/malformed-fullchain.pem" "$test_root/long-lived.key" \
    604800 "$test_root/root.crt"
expect_failure 'malformed private key' \
    validate_material "$TEST_SERVER_NAME" \
    "$test_root/long-lived-fullchain.pem" "$test_root/malformed.key" \
    604800 "$test_root/root.crt"
expect_failure 'certificate symlink' \
    validate_material "$TEST_SERVER_NAME" \
    "$test_root/fullchain-link.pem" "$test_root/long-lived.key" \
    604800 "$test_root/root.crt"
expect_failure 'private-key symlink' \
    validate_material "$TEST_SERVER_NAME" \
    "$test_root/long-lived-fullchain.pem" "$test_root/key-link.pem" \
    604800 "$test_root/root.crt"
expect_failure 'missing certificate file' \
    validate_material "$TEST_SERVER_NAME" \
    "$test_root/does-not-exist.pem" "$test_root/long-lived.key" \
    604800 "$test_root/root.crt"

printf 'Gateway TLS material validation behavior is correct\n'
