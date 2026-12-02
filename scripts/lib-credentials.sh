#!/usr/bin/env bash
# Sourced by smoke.sh and security-test.sh. The repository has no default secret (notes.md 111), so the tests find the
# generated credentials themselves, in this order: environment variables, then secrets.local.yaml (Helm install), then
# compose/.env (Compose). Nothing is printed. Sets, when found: ADMIN_PASSWORD, GRAFANA_PASSWORD, JWT_PUBLIC_KEY_FILE and
# JWT_PRIVATE_KEY_FILE (temp files, removed on exit).
_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
_yaml="$_root/secrets.local.yaml"; _env="$_root/compose/.env"
_tmp="$(mktemp -d)"; trap 'rm -rf "$_tmp"' EXIT

_yaml_val() { # key  -> value of `key: { password: "..." }`-style flow entries, e.g. admin / adminPassword
  sed -n "s/.*\b$1: *\"\([^\"]*\)\".*/\1/p" "$_yaml" | head -1
}
_yaml_pem() { # privateKeyPem | publicKeyPem
  awk -v k="  $1: |" '$0==k{on=1;next} on&&/^    /{sub(/^    /,"");print;next} on{on=0}' "$_yaml"
}
_env_val() { sed -n "s/^$1=\"\{0,1\}\([^\"]*\)\"\{0,1\}$/\1/p" "$_env" | head -1; }

# CREDENTIALS_FROM=compose picks compose/.env even when a secrets.local.yaml exists too (the Compose stack and a Helm release
# have different passwords).
if [ -f "$_yaml" ] && [ "${CREDENTIALS_FROM:-}" != compose ]; then
  [ -z "${ADMIN_PASSWORD:-}" ]   && ADMIN_PASSWORD="$(sed -n 's/^admin: *{ *password: *"\([^"]*\)".*/\1/p' "$_yaml")"
  [ -z "${GRAFANA_PASSWORD:-}" ] && GRAFANA_PASSWORD="$(_yaml_val adminPassword)"
  [ -z "${JWT_PUBLIC_KEY_FILE:-}" ]  && { _yaml_pem publicKeyPem  > "$_tmp/pub.pem"; JWT_PUBLIC_KEY_FILE="$_tmp/pub.pem"; }
  [ -z "${JWT_PRIVATE_KEY_FILE:-}" ] && { _yaml_pem privateKeyPem > "$_tmp/key.pem"; JWT_PRIVATE_KEY_FILE="$_tmp/key.pem"; }
elif [ -f "$_env" ]; then
  [ -z "${ADMIN_PASSWORD:-}" ]   && ADMIN_PASSWORD="$(_env_val ADMIN_PASSWORD)"
  [ -z "${GRAFANA_PASSWORD:-}" ] && GRAFANA_PASSWORD="$(_env_val GRAFANA_ADMIN_PASSWORD)"
  [ -z "${JWT_PUBLIC_KEY_FILE:-}" ]  && { printf '%b' "$(_env_val JWT_PUBLIC_KEY_PEM)"  > "$_tmp/pub.pem"; JWT_PUBLIC_KEY_FILE="$_tmp/pub.pem"; }
  [ -z "${JWT_PRIVATE_KEY_FILE:-}" ] && { printf '%b' "$(_env_val JWT_PRIVATE_KEY_PEM)" > "$_tmp/key.pem"; JWT_PRIVATE_KEY_FILE="$_tmp/key.pem"; }
fi
[ -s "${JWT_PUBLIC_KEY_FILE:-/dev/null}" ] || JWT_PUBLIC_KEY_FILE=""
[ -s "${JWT_PRIVATE_KEY_FILE:-/dev/null}" ] || JWT_PRIVATE_KEY_FILE=""
if [ -z "${ADMIN_PASSWORD:-}" ]; then
  echo "ADMIN_PASSWORD not found: set it, or run from a checkout that has secrets.local.yaml / compose/.env (scripts/gen-secrets.sh)." >&2
fi
