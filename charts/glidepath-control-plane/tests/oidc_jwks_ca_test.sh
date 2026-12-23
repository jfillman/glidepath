#!/usr/bin/env bash
# api.oidc.jwksCAConfigMap: unset renders no CA mount or env; set mounts the ConfigMap's ca.crt read-only and sets OIDC_JWKS_CA_FILE.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
fail=0
ok()  { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
render() { helm template t . -f tests/values.example.yaml --set api.oidc.issuer=https://dex.example/dex --set 'api.oidc.allowedUsers={a}' "$@" --show-only templates/api/glidepath-api.yaml; }
api() { yq 'select(.kind == "Deployment") | '"$1"; }
off="$(render)" || exit 1
[[ -z "$(api '.spec.template.spec.containers[] | select(.name == "api") | .env[] | select(.name == "OIDC_JWKS_CA_FILE")' <<<"${off}")" ]] && ok "default: no OIDC_JWKS_CA_FILE" || bad "default sets OIDC_JWKS_CA_FILE"
[[ -z "$(api '.spec.template.spec.volumes[] | select(.name == "oidc-jwks-ca")' <<<"${off}")" ]] && ok "default: no CA volume" || bad "default mounts a CA volume"
on="$(render --set api.oidc.jwksCAConfigMap=hangar-cluster-ca)"
[[ "$(api '.spec.template.spec.containers[] | select(.name == "api") | .env[] | select(.name == "OIDC_JWKS_CA_FILE") | .value' <<<"${on}")" == /var/run/glidepath/oidc-jwks-ca/ca.crt ]] && ok "set: OIDC_JWKS_CA_FILE" || bad "set: env"
[[ "$(api '.spec.template.spec.volumes[] | select(.name == "oidc-jwks-ca") | .configMap.name' <<<"${on}")" == hangar-cluster-ca ]] && ok "set: ConfigMap volume" || bad "set: volume"
[[ "$(api '.spec.template.spec.containers[] | select(.name == "api") | .volumeMounts[] | select(.name == "oidc-jwks-ca") | .readOnly' <<<"${on}")" == true ]] && ok "set: read-only mount" || bad "set: mount"
exit "${fail}"
