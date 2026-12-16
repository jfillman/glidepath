#!/usr/bin/env bash
# Sets one image key in a values.yaml to <image>, unless the file already pins a sha-<commit> that this run's commit
# does not contain (a newer run pinned first: an older run never replaces a newer pin). A pin with any other tag
# (a hand-made one such as p4-48fca37) or none is replaced.
# Usage: pin-image.sh <values-file> <key> <image> <this-run-commit>
# Run it inside the git checkout whose history holds the pinned commits. Exit 0 when it changed the line, left it
# alone, or found it already set; the caller commits whatever `git diff` shows.
set -euo pipefail
values="${1:?values file}" key="${2:?key}" image="${3:?image}" mine="${4:?commit}"
[[ "${key}" =~ ^[A-Za-z][A-Za-z0-9]*$ ]] || { echo "bad key '${key}'"; exit 1; }
[[ "${image}" =~ ^[^[:space:]\|\&]+:sha-[0-9a-f]+@sha256:[0-9a-f]{64}$ ]] || { echo "image '${image}' is not <repo>:sha-<short>@sha256:<digest>"; exit 1; }
grep -q "^${key}: " "${values}" || { echo "${values} has no ${key} line"; exit 1; }
current="$(sed -n "s|^${key}: .*:sha-||p" "${values}" | sed 's|@.*||')"
if [[ -n "${current}" ]] && git cat-file -e "${current}^{commit}" 2>/dev/null \
  && ! git merge-base --is-ancestor "${current}" "${mine}"; then
  echo "${key} already runs sha-${current}, which this run's commit does not contain; leaving it alone"
  exit 0
fi
sed -i.bak "s|^${key}: .*|${key}: ${image}|" "${values}" && rm -f "${values}.bak"
grep -qxF "${key}: ${image}" "${values}" || { echo "${key} was not written"; exit 1; }
echo "${key}: ${image}"
