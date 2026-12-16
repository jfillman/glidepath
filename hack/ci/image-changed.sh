#!/usr/bin/env bash
# Does an image need a build? Exit 0: yes. Exit 1: no, its source is unchanged. Exit 2: the question could not be answered; the
# caller must fail, not skip the image.
# The comparison starts at the commit of the image pinned now (sha-<commit> under <key> in <values-file>), not at the push's own
# start: GitHub keeps one waiting run per concurrency group, so a push can lose its run, and the next run must still build its
# change. A manual run, a pin with no sha- tag, or a pinned commit this checkout cannot name builds the image.
# Usage: image-changed.sh <event-name> <values-file> <key> <paths>   (paths: an extended regular expression)
set -uo pipefail
[[ $# -eq 4 && -n "$3" && -n "$4" ]] || { echo "usage: image-changed.sh <event-name> <values-file> <key> <paths>" >&2; exit 2; }
event="$1" values="$2" key="$3" paths="$4"
[[ "${event}" == workflow_dispatch ]] && exit 0
grep -q "^${key}: " "${values}" || { echo "${values} has no ${key} line" >&2; exit 2; }
git rev-parse -q --verify 'HEAD^{commit}' >/dev/null || { echo "not in a git checkout" >&2; exit 2; }
pinned="$(sed -n "s|^${key}: .*:sha-\([0-9a-f]*\).*|\1|p" "${values}")" || exit 2
[[ -n "${pinned}" ]] || exit 0
git rev-parse -q --verify "${pinned}^{commit}" >/dev/null 2>&1 || exit 0
files="$(git diff --name-only "${pinned}" HEAD)" || { echo "git diff ${pinned} failed" >&2; exit 2; }
# A here-string, not a pipe: grep -q exits at the first match and a pipe would report that as SIGPIPE under pipefail.
# grep's own codes are the answer: 0 a match, 1 none, 2 an error (a bad expression).
grep -qE "${paths}" <<< "${files}"
