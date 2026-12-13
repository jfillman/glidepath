#!/usr/bin/env bash
# doraExporterImage and tektonResultsRelayImage are written by platform-images-ci.yaml as
# <repo>:sha-<short>@sha256:<digest> (A-35 b): the chart must render each whole string unchanged, the values must hold
# a valid form, and the workflow's post-write guard (grep -qxF "<key>: <image>") must accept the new form.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
fail=0
ok()  { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
digest="sha256:$(printf 'a%.0s' {1..64})"
check() { # key template container repo
  local key="$1" tpl="$2" ctr="$3" repo="$4" pinned got want
  pinned="ghcr.io/example/${repo}:sha-0123abc@${digest}"
  got="$(helm template t . -f tests/values.example.yaml --set "${key}=${pinned}" --show-only "templates/${tpl}" \
    | yq "select(.kind == \"Deployment\") | .spec.template.spec.containers[] | select(.name == \"${ctr}\") | .image")"
  [[ "${got}" == "${pinned}" ]] && ok "a tag@digest ${key} renders unchanged" || bad "tag@digest ${key}: '${got}'"
  want="$(yq ".${key}" values.yaml)"
  [[ "${want}" =~ ^[^@]+:sha-[0-9a-f]+(@sha256:[0-9a-f]{64})?$ ]] && ok "${key} is sha-<short>[@sha256:<digest>]" || bad "${key} form: '${want}'"
  printf '%s: %s\n' "${key}" "${want}" | grep -qxF "${key}: ${want}" && ok "the post-write guard accepts ${key}" || bad "guard on ${key}"
  local tmp; tmp="$(mktemp)"; printf '%s: %s\n' "${key}" "${pinned}" > "${tmp}"
  grep -qxF "${key}: ${pinned}" "${tmp}" && ok "the post-write guard accepts a pinned ${key}" || bad "guard on pinned ${key}"
  rm -f "${tmp}"
}
check doraExporterImage dora-exporter/deployment.yaml exporter glidepath-dora-exporter
check tektonResultsRelayImage tekton/tekton-results-relay.yaml relay glidepath-tekton-results-relay
exit "${fail}"
