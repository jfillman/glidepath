#!/usr/bin/env bash
# Does broker-image-ci need to build <command> (token-review-interceptor or glidepath-relay)? Exit 0 for yes.
# A change under glidepath/broker/cmd/<command>/ rebuilds that image only; glidepath/broker/internal/, go.mod, go.sum,
# this script and the workflow rebuild both (they are compiled into both). A manual run, or a push with no usable
# base, builds both. Usage: broker-images-changed.sh <command> <event-name> <before-sha>
set -euo pipefail
cmd="${1:?command}" event="${2:-}" before="${3:-}"
[ "${event}" = workflow_dispatch ] && exit 0
case "${before}" in "" | 0000000000000000000000000000000000000000) exit 0 ;; esac
git cat-file -e "${before}^{commit}" 2>/dev/null || exit 0
# The whole push, not only its last commit: a source change followed by a docs-only commit still builds.
files="$(git diff --name-only "${before}" HEAD)"
# A here-string, not a pipe: grep -q exits at the first match and a pipe would report that as SIGPIPE under pipefail.
grep -qE "^(glidepath/broker/cmd/${cmd}/|glidepath/broker/(internal/|go\.mod$|go\.sum$)|hack/ci/(broker-images-changed|pin-image|smoke-relay)\.sh$|\.github/workflows/broker-image-ci\.yaml$)" <<< "${files}"
