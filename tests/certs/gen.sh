#!/usr/bin/env bash
# 生成测试用证书：只用于 tests/，私钥公开，不要用在别处
#   ca.pem             : 测试 CA
#   server.pem/-key    : 127.0.0.1 / localhost 的服务端证书
#   client.pem/-key    : mTLS 客户端证书
#   other-ca.pem       : 另一个 CA，用来测试 CA 不匹配
# 有效期 100 年，证书带 python 3.13 起 VERIFY_X509_STRICT 要求的扩展
set -euo pipefail
cd "$(dirname "$0")"
DAYS=36500
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

key() { openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$1"; }

ca() {
  key "$TMP/$1-key.pem"
  openssl req -x509 -new -key "$TMP/$1-key.pem" -sha256 -days "$DAYS" -subj "/CN=$2" \
    -addext 'basicConstraints=critical,CA:TRUE' \
    -addext 'keyUsage=critical,keyCertSign,cRLSign' \
    -addext 'subjectKeyIdentifier=hash' \
    -out "$1.pem"
}

leaf() {
  key "$1-key.pem"
  openssl req -new -key "$1-key.pem" -subj "/CN=$2" -out "$TMP/$1.csr"
  printf '%s\n' 'basicConstraints=critical,CA:FALSE' 'keyUsage=critical,digitalSignature' \
    'subjectKeyIdentifier=hash' 'authorityKeyIdentifier=keyid' "$3" > "$TMP/$1.ext"
  openssl x509 -req -in "$TMP/$1.csr" -CA ca.pem -CAkey "$TMP/ca-key.pem" -CAcreateserial \
    -CAserial "$TMP/ca.srl" -sha256 -days "$DAYS" -extfile "$TMP/$1.ext" -out "$1.pem"
}

ca ca 'prom-textfile test CA'
ca other-ca 'prom-textfile other test CA'
leaf server localhost $'extendedKeyUsage=serverAuth\nsubjectAltName=IP:127.0.0.1,DNS:localhost'
leaf client prom-textfile-client 'extendedKeyUsage=clientAuth'
chmod 644 ./*.pem
