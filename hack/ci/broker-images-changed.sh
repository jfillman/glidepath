#!/usr/bin/env bash
# Does broker-image-ci need to build <command> (token-review-interceptor or glidepath-relay)? Exit codes as image-changed.sh:
# 0 yes, 1 unchanged, 2 could not be answered.
# A change under glidepath/broker/cmd/<command>/ rebuilds that image only; glidepath/broker/internal/, go.mod, go.sum,
# these scripts and the workflow rebuild both (they are compiled into both).
# Usage: broker-images-changed.sh <command> <event-name> <values-file> <key>
set -uo pipefail
[[ $# -eq 4 && -n "$1" ]] || { echo "usage: broker-images-changed.sh <command> <event-name> <values-file> <key>" >&2; exit 2; }
paths="^(glidepath/broker/cmd/$1/|glidepath/broker/(internal/|go\.mod$|go\.sum$)|hack/ci/(broker-images-changed|image-changed|pin-image|smoke-relay)\.sh$|\.github/workflows/broker-image-ci\.yaml$)"
exec bash "$(dirname "${BASH_SOURCE[0]}")/image-changed.sh" "$2" "$3" "$4" "${paths}"
