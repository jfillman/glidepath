#!/usr/bin/env bash
# Does broker-image-ci need to build <command> (token-review-interceptor or glidepath-relay)? Exit 0 for yes.
# A change under glidepath/broker/cmd/<command>/ rebuilds that image only; glidepath/broker/internal/, go.mod, go.sum,
# this script and the workflow rebuild both (they are compiled into both).
# The comparison starts at the commit of the image pinned now (sha-<commit> under <key> in <values-file>), not at the push's own
# start: GitHub keeps one waiting run per concurrency group, so a push can lose its run, and the next run must still build its
# change. A manual run, a pin with no sha- tag, or a pinned commit this checkout cannot name builds the image.
# Usage: broker-images-changed.sh <command> <event-name> <values-file> <key>
set -euo pipefail
cmd="${1:?command}" event="${2?event}" values="${3:?values file}" key="${4:?key}"
[ "${event}" = workflow_dispatch ] && exit 0
pinned="$(sed -n "s|^${key}: .*:sha-\([0-9a-f]*\).*|\1|p" "${values}")"
[ -n "${pinned}" ] || exit 0
git rev-parse -q --verify "${pinned}^{commit}" >/dev/null 2>&1 || exit 0
files="$(git diff --name-only "${pinned}" HEAD)"
# A here-string, not a pipe: grep -q exits at the first match and a pipe would report that as SIGPIPE under pipefail.
grep -qE "^(glidepath/broker/cmd/${cmd}/|glidepath/broker/(internal/|go\.mod$|go\.sum$)|hack/ci/(broker-images-changed|pin-image|smoke-relay)\.sh$|\.github/workflows/broker-image-ci\.yaml$)" <<< "${files}"
