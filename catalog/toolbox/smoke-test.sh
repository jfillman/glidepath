#!/usr/bin/env bash
# Run inside a newly built toolbox image, as its own user, with the repository mounted read-only at /repo:
#   docker run --rm -v "$PWD:/repo:ro" <image> bash /repo/catalog/toolbox/smoke-test.sh
# Checks what nearly every pipeline step relies on: the tools start, the baked files are this commit's, the shared libraries
# load, and the baked schema compiles in the image's own yajsv.
set -euo pipefail
fail() { echo "FAIL: $*" >&2; exit 1; }

[[ "$(id -u)" == 65532 ]] || fail "runs as uid $(id -u), not 65532"
[[ "${PLATFORM_LIB:-}" == /opt/platform/lib ]] || fail "PLATFORM_LIB is '${PLATFORM_LIB:-}'"
bash /repo/catalog/toolbox/versions.sh || fail "a tool is missing or does not start"

n=0
for f in /repo/catalog/lib/*; do
  cmp "${f}" "${PLATFORM_LIB}/${f##*/}" || fail "${f##*/} in the image is not this commit's (is it in the Dockerfile?)"
  n=$((n + 1))
done
[[ "${n}" -ge 6 ]] || fail "compared only ${n} library files"
for f in "${PLATFORM_LIB}"/*.sh; do
  bash -n "${f}" || fail "${f##*/} does not parse"
done
cmp /repo/schemas/cicd.schema.json /opt/platform/schemas/cicd.schema.json || fail "the schema in the image is not this commit's"

work="$(mktemp -d)"
n=0
for f in /repo/docs/user/examples/*.yaml; do
  yq -o=json '.' "${f}" > "${work}/config.json"
  yajsv -q -s /opt/platform/schemas/cicd.schema.json "${work}/config.json" || fail "${f##*/} does not validate"
  n=$((n + 1))
done
[[ "${n}" -gt 0 ]] || fail "no example was validated"
# yajsv must refuse something, or the loop above proves nothing.
yq -o=json '.build.agent = "no-such-agent"' /repo/docs/user/examples/02-standard-ci.yaml > "${work}/config.json"
if yajsv -q -s /opt/platform/schemas/cicd.schema.json "${work}/config.json" >/dev/null 2>&1; then fail "an unknown build agent was accepted"; fi

# Every build agent the baked schema allows has an image in the baked map (stage-preflight looks it up there).
while read -r agent; do
  grep -qE "^${agent//./\\.}=" "${PLATFORM_LIB}/build-agents.env" || fail "build agent ${agent} has no image in build-agents.env"
done < <(jq -r '.properties.build.properties.agent.enum[]' /opt/platform/schemas/cicd.schema.json)

[[ -s /etc/glidepath/github-web-flow.gpg ]] || fail "the GitHub web-flow keyring is missing"
echo "toolbox smoke test passed ($(uname -m))"
