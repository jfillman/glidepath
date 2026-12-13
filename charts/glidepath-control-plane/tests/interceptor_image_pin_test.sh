#!/usr/bin/env bash
# interceptorImage is written by broker-image-ci.yaml as <repo>:sha-<short>@sha256:<digest> (A-35 b): the chart must
# render that whole string unchanged, and the values must hold a valid form.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
fail=0
ok()  { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
pinned="ghcr.io/example/glidepath-token-review-interceptor:sha-0123abc@sha256:$(printf 'a%.0s' {1..64})"
got="$(helm template t . -f tests/values.example.yaml --set "interceptorImage=${pinned}" --show-only templates/broker/interceptor.yaml \
  | yq 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "interceptor") | .image')"
[[ "${got}" == "${pinned}" ]] && ok "a tag@digest interceptorImage renders unchanged" || bad "tag@digest interceptorImage: '${got}'"
want="$(yq '.interceptorImage' values.yaml)"
[[ "${want}" =~ ^[^@]+:sha-[0-9a-f]+(@sha256:[0-9a-f]{64})?$ ]] && ok "interceptorImage is sha-<short>[@sha256:<digest>]" || bad "interceptorImage form: '${want}'"
exit "${fail}"
