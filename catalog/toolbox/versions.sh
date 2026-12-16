#!/usr/bin/env bash
# Prints one "<tool> <version>" line for every tool the toolbox image ships, then every Alpine package. Run inside an image
# (toolbox-image-ci.yaml mounts it), so it also reads an image built before this file existed: two images are compared by a diff.
# A tool that is missing or does not start prints "<tool> FAILED" and the script exits 1.
set -uo pipefail
rc=0
v() { # <tool> <command...>: the first version-looking word of its output, or "starts" when it prints none
  local tool="$1" out found; shift
  if out="$(timeout 60 "$@" 2>&1)"; then
    found="$(grep -oE 'v?[0-9]+\.[0-9]+(\.[0-9]+)?([-+._][0-9A-Za-z.]+)?' <<<"${out}" | sed -n 1p)"
    echo "${tool} ${found:-starts}"
  else
    echo "${tool} FAILED"; echo "${tool}: ${out:0:300}" >&2; rc=1
  fi
}
v bash bash --version
v jq jq --version
v git git --version
v curl curl --version
v openssl openssl version
v gpgv gpgv --version
v xmllint xmllint --version
v timeout timeout --version
# otel-cli has no version command, and testkube's asks a cluster; the Dockerfile pins both. Their checksums show a change.
started() { # <tool>: it starts, and the checksum of its binary
  if timeout 60 "$1" --help >/dev/null 2>&1; then echo "$1 sha256:$(sha256sum "$(command -v "$1")" | cut -c1-16)"; else echo "$1 FAILED"; rc=1; fi
}
started otel-cli
v yq yq --version
v kubectl kubectl version --client
v gitsign gitsign --version
v ec ec version
v cosign cosign version
v trivy trivy --version
started testkube
v oras oras version
v oasdiff oasdiff --version
v yajsv yajsv -v
v kyverno kyverno version
apk list --installed 2>/dev/null | awk '{print "apk", $1}' | sort
exit "${rc}"
