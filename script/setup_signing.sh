#!/bin/bash
set -euo pipefail

# One-time setup for a persistent local macOS Code Signing certificate in the login Keychain.
# Once created and trusted, Murmur keeps the exact same Designated Requirement across rebuilds
# and version updates — macOS TCC (Accessibility & Microphone) permissions will NOT reset.

IDENTITY="${MURMUR_SIGN_IDENTITY:-Murmur Code Signing}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
OPENSSL="/usr/bin/openssl"
[[ -x "$OPENSSL" ]] || OPENSSL="$(command -v openssl)"

find_valid_hash() {
  security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null \
    | awk -v name="\"$IDENTITY\"" 'index($0, name) { print $2; exit }'
}

existing_hash="$(find_valid_hash || true)"
if [[ -n "$existing_hash" ]]; then
  echo "已存在有效的本地代码签名证书：$IDENTITY ($existing_hash)"
  exit 0
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/murmur-sign.XXXXXX")"
chmod 700 "$tmp"
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3_codesign
prompt = no

[dn]
CN = $IDENTITY
O = Murmur Local Dev

[v3_codesign]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

echo "正在生成 10 年期本地代码签名证书：$IDENTITY ..."
"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 \
  -keyout "$tmp/key.pem" \
  -out "$tmp/cert.pem" \
  -config "$tmp/cert.cnf" >/dev/null 2>&1

pass="$("$OPENSSL" rand -hex 16)"
"$OPENSSL" pkcs12 -export \
  -inkey "$tmp/key.pem" \
  -in "$tmp/cert.pem" \
  -out "$tmp/identity.p12" \
  -name "$IDENTITY" \
  -passout "pass:$pass" >/dev/null 2>&1

echo "正在导入到登录钥匙串（允许 codesign 静默使用）..."
security import "$tmp/identity.p12" \
  -k "$KEYCHAIN" \
  -P "$pass" \
  -T /usr/bin/codesign \
  -T /usr/bin/security >/dev/null

echo "正在将证书设为受信任的代码签名身份（macOS 将弹出一次 Touch ID / 密码确认）..."
security add-trusted-cert -p codeSign -k "$KEYCHAIN" "$tmp/cert.pem"

new_hash="$(find_valid_hash || true)"
if [[ -z "$new_hash" ]]; then
  echo "证书已导入，但未检测到受信任状态。请在「钥匙串访问」中将「${IDENTITY}」的「代码签名」设为始终信任。" >&2
  exit 1
fi

echo "完成！持久签名证书已就绪：$IDENTITY ($new_hash)"
echo "后续使用 ./script/build_and_run.sh --install 构建升级时，辅助功能与麦克风权限将自动保留。"
