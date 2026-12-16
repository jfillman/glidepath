#!/usr/bin/env bash
# relayImage is checked too, but also accepts the hand-made tag it had before broker-image-ci.yaml first pinned it
# (p4-48fca37, no digest): the test passes before and after that first pin, and after a rollback to the old image.
# doraExporterImage and tektonResultsRelayImage are written by platform-images-ci.yaml as
# <repo>:sha-<short>@sha256:<digest> (A-35 b): the chart must render each whole string unchanged, the values must hold
# a valid form, and the workflow's post-write guard (grep -qxF "<key>: <image>") must accept the new form.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
fail=0
ok()  { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
digest="sha256:$(printf 'a%.0s' {1..64})"
default_form='^[^@]+:sha-[0-9a-f]+(@sha256:[0-9a-f]{64})?$'
check() { # key template container repo [form-regex] [extra --set]
  local key="$1" tpl="$2" ctr="$3" repo="$4" form="${5:-${default_form}}" extra="${6:-}" pinned got want
  pinned="ghcr.io/example/${repo}:sha-0123abc@${digest}"
  got="$(helm template t . -f tests/values.example.yaml --set "${key}=${pinned}" ${extra:+--set "${extra}"} --show-only "templates/${tpl}" \
    | yq "select(.kind == \"Deployment\") | .spec.template.spec.containers[] | select(.name == \"${ctr}\") | .image")"
  [[ "${got}" == "${pinned}" ]] && ok "a tag@digest ${key} renders unchanged" || bad "tag@digest ${key}: '${got}'"
  want="$(yq ".${key}" values.yaml)"
  [[ "${want}" =~ ${form} ]] && ok "${key} has a valid form" || bad "${key} form: '${want}'"
  printf '%s: %s\n' "${key}" "${want}" | grep -qxF "${key}: ${want}" && ok "the post-write guard accepts ${key}" || bad "guard on ${key}"
  local tmp; tmp="$(mktemp)"; printf '%s: %s\n' "${key}" "${pinned}" > "${tmp}"
  grep -qxF "${key}: ${pinned}" "${tmp}" && ok "the post-write guard accepts a pinned ${key}" || bad "guard on pinned ${key}"
  rm -f "${tmp}"
}
check doraExporterImage dora-exporter/deployment.yaml exporter glidepath-dora-exporter
check tektonResultsRelayImage tekton/tekton-results-relay.yaml relay glidepath-tekton-results-relay
check relayImage clusters/glidepath-relay.yaml relay glidepath-relay '^[^@]+:(sha-[0-9a-f]+(@sha256:[0-9a-f]{64})?|p4-[0-9a-f]+)$' 'clusters[0].name=remote-one,clusters[0].relaySecretName=relay-remote-one'
# The pin script broker-image-ci.yaml runs: sets the line, never moves back, replaces a hand-made tag.
pin="../../hack/ci/pin-image.sh"
work="$(mktemp -d)"; trap 'rm -rf "${work}"' EXIT
git -C "${work}" init -q && git -C "${work}" config user.email t@example.com && git -C "${work}" config user.name t
printf 'relayImage: ghcr.io/example/glidepath-relay:p4-48fca37\ninterceptorImage: x\n' > "${work}/v.yaml"
git -C "${work}" add v.yaml && git -C "${work}" commit -qm one && c1="$(git -C "${work}" rev-parse HEAD)"
git -C "${work}" commit -q --allow-empty -m two && c2="$(git -C "${work}" rev-parse HEAD)"
new="ghcr.io/example/glidepath-relay:sha-${c2:0:7}@${digest}"
( cd "${work}" && bash "${OLDPWD}/${pin}" v.yaml relayImage "${new}" "${c2}" >/dev/null ) && grep -qxF "relayImage: ${new}" "${work}/v.yaml" \
  && ok "pin-image.sh replaces a hand-made tag" || bad "pin-image.sh did not replace p4-48fca37"
old="ghcr.io/example/glidepath-relay:sha-${c1:0:7}@${digest}"
( cd "${work}" && bash "${OLDPWD}/${pin}" v.yaml relayImage "${old}" "${c1}" >/dev/null ) && grep -qxF "relayImage: ${new}" "${work}/v.yaml" \
  && ok "pin-image.sh never replaces a newer pin with an older run's" || bad "pin-image.sh moved the pin backwards"
grep -qxF "interceptorImage: x" "${work}/v.yaml" && ok "pin-image.sh leaves other keys alone" || bad "pin-image.sh touched another key"
# A short id that names two commits: the older run must not win because git cannot pick one. The second commit with the same prefix is
# made by a git stub, since finding a real one takes too long.
mkdir "${work}/bin"; real_git="$(command -v git)"
printf '#!/usr/bin/env bash\ncase "$*" in "rev-parse --disambiguate=%s") echo %s; echo %s;; *"%s^{commit}"*) exit 128;; *) exec %s "$@";; esac\n' \
  "${c2:0:7}" "${c1}" "${c2}" "${c2:0:7}" "${real_git}" > "${work}/bin/git"; chmod +x "${work}/bin/git"
( cd "${work}" && PATH="${work}/bin:${PATH}" bash "${OLDPWD}/${pin}" v.yaml relayImage "${old}" "${c1}" >/dev/null ) && grep -qxF "relayImage: ${new}" "${work}/v.yaml" \
  && ok "pin-image.sh: an ambiguous pin is not replaced by an older run" || bad "pin-image.sh replaced an ambiguous pin"
git -C "${work}" commit -q --allow-empty -m three && c3="$(git -C "${work}" rev-parse HEAD)"
newer="ghcr.io/example/glidepath-relay:sha-${c3:0:7}@${digest}"
( cd "${work}" && PATH="${work}/bin:${PATH}" bash "${OLDPWD}/${pin}" v.yaml relayImage "${newer}" "${c3}" >/dev/null ) && grep -qxF "relayImage: ${newer}" "${work}/v.yaml" \
  && ok "pin-image.sh: ... and is replaced by a run that contains every commit it can mean" || bad "pin-image.sh kept an ambiguous pin forever"
printf 'relayImage: ghcr.io/example/glidepath-relay:sha-%s@%s\n' 0000000 "${digest}" > "${work}/gone.yaml"
( cd "${work}" && bash "${OLDPWD}/${pin}" gone.yaml relayImage "${newer}" "${c3}" >/dev/null ) && grep -qxF "relayImage: ${newer}" "${work}/gone.yaml" \
  && ok "pin-image.sh replaces a pin whose commit is gone" || bad "pin-image.sh kept a pin whose commit is gone"
# broker-images-changed.sh compares with the pinned commit, so the change of a push whose own run was dropped is still built.
changed="../../hack/ci/broker-images-changed.sh"
src="${work}/src"; mkdir -p "${src}/glidepath/broker/cmd/token-review-interceptor" "${src}/glidepath/broker/cmd/glidepath-relay"
git -C "${src}" init -q; git -C "${src}" config user.email t@example.com; git -C "${src}" config user.name t
step() { echo "$1" >> "${src}/$2"; git -C "${src}" add -A; git -C "${src}" commit -qm "$1"; }
step base README; base="$(git -C "${src}" rev-parse --short HEAD)"
printf 'interceptorImage: ghcr.io/example/i:sha-%s@%s\nrelayImage: ghcr.io/example/r:sha-%s@%s\nhandImage: ghcr.io/example/h:p4-48fca37\n' "${base}" "${digest}" "${base}" "${digest}" > "${src}/values.yaml"
needs() { ( cd "${src}" && bash "${OLDPWD}/${changed}" "$1" push values.yaml "$2" ) && echo yes || echo no; }
step docs README
[[ "$(needs token-review-interceptor interceptorImage) $(needs glidepath-relay relayImage)" == "no no" ]] && ok "broker-images-changed.sh: no source change, no build" || bad "broker-images-changed.sh builds without a source change"
[[ "$(needs glidepath-relay handImage)" == yes ]] && ok "broker-images-changed.sh: a hand-made pin builds" || bad "broker-images-changed.sh skips a hand-made pin"
step "push B, whose run is dropped" glidepath/broker/cmd/token-review-interceptor/main.go
[[ "$(needs token-review-interceptor interceptorImage) $(needs glidepath-relay relayImage)" == "yes no" ]] && ok "broker-images-changed.sh: only the changed command builds" || bad "broker-images-changed.sh: wrong image after push B"
step "push C" glidepath/broker/cmd/glidepath-relay/main.go
[[ "$(needs token-review-interceptor interceptorImage) $(needs glidepath-relay relayImage)" == "yes yes" ]] && ok "broker-images-changed.sh: the dropped push's change is still built" || bad "broker-images-changed.sh lost the dropped push's change"
# Exit 1 alone means unchanged. A question that cannot be answered is 2, which both workflows fail on.
code() { ( cd "${src}" && bash "${OLDPWD}/$1" "${@:2}" >/dev/null 2>&1 ); echo $?; }
any="../../hack/ci/image-changed.sh"
[[ "$(code "${any}" push values.yaml relayImage '^nothing/') $(code "${any}" push values.yaml relayImage '^glidepath/broker/')" == "1 0" ]] \
  && ok "image-changed.sh: 1 unchanged, 0 changed" || bad "image-changed.sh: wrong code for changed or unchanged"
[[ "$(code "${any}" push missing.yaml relayImage x) $(code "${any}" push values.yaml noSuchImage x) $(code "${any}" push values.yaml relayImage '(') $(code "${any}" push values.yaml relayImage)" == "2 2 2 2" ]] \
  && ok "image-changed.sh: a missing file, key or argument and a bad expression are errors, not 'unchanged'" || bad "image-changed.sh reports an error as unchanged"
[[ "$(code "${changed}" glidepath-relay push missing.yaml relayImage)" == 2 ]] && ok "broker-images-changed.sh passes the error on" || bad "broker-images-changed.sh hides an error"
[[ "$(code "${any}" workflow_dispatch values.yaml relayImage '^nothing/')" == 0 ]] && ok "image-changed.sh: a manual run builds" || bad "image-changed.sh: a manual run does not build"
for wf in broker-image-ci platform-images-ci; do
  f="../../.github/workflows/${wf}.yaml"
  grep -q 'changed.sh' "${f}" && grep -qF '1) echo "skip ${name}: unchanged"; continue;; *) echo "::error::' "${f}" && ! grep -qF '|| { echo "skip' "${f}" \
    && ok "${wf} skips on 1 only" || bad "${wf} can skip an image on an error"
done
exit "${fail}"
