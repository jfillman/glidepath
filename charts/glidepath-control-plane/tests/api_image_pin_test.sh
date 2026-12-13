#!/usr/bin/env bash
# apiImage is written by api-ci.yaml as <repo>:sha-<short>@sha256:<digest> (A-35 b): the chart must render that
# whole string unchanged, the values must hold a valid form, and the workflow's idempotency parse must read the
# commit out of both the old (tag only) and the new (tag and digest) form.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
fail=0
ok()  { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
pinned="ghcr.io/example/glidepath-api:sha-0123abc@sha256:$(printf 'a%.0s' {1..64})"
got="$(helm template t . -f tests/values.example.yaml --set "apiImage=${pinned}" --show-only templates/api/glidepath-api.yaml \
  | yq 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "api") | .image')"
[[ "${got}" == "${pinned}" ]] && ok "a tag@digest apiImage renders unchanged" || bad "tag@digest apiImage: '${got}'"
want="$(yq '.apiImage' values.yaml)"
[[ "${want}" =~ ^[^@]+:sha-[0-9a-f]+(@sha256:[0-9a-f]{64})?$ ]] && ok "apiImage is sha-<short>[@sha256:<digest>]" || bad "apiImage form: '${want}'"
for v in "x/y:sha-0123abc" "${pinned}"; do
  c="$(printf 'apiImage: %s\n' "${v}" | sed -n 's|^apiImage: .*:sha-||p' | sed 's|@.*||')"
  [[ "${c}" == 0123abc ]] && ok "commit parsed from ${v}" || bad "commit parse of ${v}: '${c}'"
done
exit "${fail}"
