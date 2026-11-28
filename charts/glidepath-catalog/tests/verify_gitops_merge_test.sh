#!/usr/bin/env bash
# Runs verify-gitops-merge.yaml's real script (CG-5, docs/admin/commit-signing.md "A config change": the merge half of provenance's
# config variant, run by bypass-merge-check) against recorded commits (fixtures/commits) with GitHub's real web-flow keyring and real
# gpgv. Stubbed: the GitHub API and glidepath-api's classification (curl), kubectl (the two ConfigMaps), the token helper, `git
# fetch` (loads a fixture object) and the Slack webhook (recorded).
# It judges only a merged PR whose stored classification is a config change that needs no render check; everything else, and every
# doubt, is out of scope (judged as an image release). Every other path has a negative case.
# Needs helm, python3 (pyyaml), yq (mikefarah v4), jq, git, gpg and gpgv. Usage: charts/glidepath-catalog/tests/verify_gitops_merge_test.sh
set -u
cd "$(dirname "$0")/../../.."
fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
fixtures="$(pwd)/charts/glidepath-catalog/tests/fixtures/commits"

helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml --show-only templates/tasks/verify-gitops-merge.yaml > "${tmp}/task.yaml" || exit 1
yq -r '.spec.steps[0].script' "${tmp}/task.yaml" \
  | sed "s#\$(results.verdict.path)#${tmp}/out/verdict#; s#/var/run/secrets/slack#${tmp}/slack#" > "${tmp}/script.sh"
grep -q '\$(results' "${tmp}/script.sh" && { echo "FAIL: an unreplaced result path in the script"; exit 1; }
for n in GUARDRAIL_MATRIX APPLICABILITY_JQ CLASSIFICATION_API_URL; do
  yq -r ".spec.steps[0].env[] | select(.name == \"${n}\") | .value" "${tmp}/task.yaml" > "${tmp}/env-${n}"
  [[ -s "${tmp}/env-${n}" ]] || { echo "FAIL: the step has no ${n}"; exit 1; }
done
echo na-tok > "${tmp}/na-token"
gpg --dearmor < catalog/toolbox/github-web-flow.asc > "${tmp}/web-flow.gpg"

mkdir -p "${tmp}/lib" "${tmp}/bin" "${tmp}/out" "${tmp}/slack"
echo 'github_app_installation_token() { echo faketoken; }' > "${tmp}/lib/github-app.sh"
cat > "${tmp}/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="" out="" prev="" data="" post=false
for a in "$@"; do
  [[ "${a}" == http* ]] && url="${a}"
  [[ "${prev}" == -o ]] && out="${a}"
  [[ "${prev}" == -d ]] && data="${a}"
  [[ "${a}" == POST ]] && post=true
  prev="${a}"
done
if ${post}; then printf '%s' "${data}" > "${SLACK_OUT}"; exit 0; fi
case "${url}" in
  */classification*)
    [[ -z "${CLS_DOWN:-}" ]] || exit 7
    if [[ -n "${CLS}" ]]; then printf '%s' "${CLS}" > "${out}"; printf 200; else echo '{}' > "${out}"; printf 404; fi ;;
  */repos/o/gitops-app/pulls/77) printf '%s' "${API_PR}" ;;
  */repos/o/gitops-app/issues/77/comments*\&page=2) [[ "${API_COMMENTS_P2:-}" != FAIL ]] || exit 22; printf '%s' "${API_COMMENTS_P2:-[]}" ;;
  */repos/o/gitops-app/issues/77/comments*\&page=3) printf '%s' "${API_COMMENTS_P3:-[]}" ;;
  */repos/o/gitops-app/issues/77/comments*\&page=1) printf '%s' "${API_COMMENTS}" ;;
  */repos/o/gitops-app/issues/77/comments*) printf '%s' '[]' ;;
  *) echo "curl stub: unexpected URL ${url}" >&2; exit 22 ;;
esac
STUB
cat > "${tmp}/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"configmap release-signing-policy"*) printf '%s' "${POLICY}" ;;
  *"configmap app-policy-config"*) exit 1 ;;
  *) echo "kubectl stub: unexpected $*" >&2; exit 1 ;;
esac
STUB
cat > "${tmp}/bin/git" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "fetch" ]]; then
  sha="\${!#}"
  [[ -f "${fixtures}/\${sha}.commit" ]] || { echo "git stub: no fixture for \${sha}" >&2; exit 128; }
  "${REAL_GIT:=$(command -v git)}" hash-object -t commit -w "${fixtures}/\${sha}.commit" >/dev/null
  printf '%s\t\t%s\n' "\${sha}" "fixture" > "\$("${REAL_GIT}" rev-parse --git-dir)/FETCH_HEAD"
  exit 0
fi
exec "${REAL_GIT}" "\$@"
STUB
chmod +x "${tmp}/bin/"*

H=4922bf52856b1b9df64d40ffcebc6a4911ff665a   # unsigned: the PR's head
S=4416b513b49a5170c26232f0197a3f7f1c907d31   # a real squash merge signed by GitHub's web-flow key
ROGUE=1338a87a5ce7699c592b00e821bde5e6bfd3634f # signed by an unknown key
HEAD_SHA=3333333333333333333333333333333333333333
policy() { # enabled mergers-json
  jq -cn --argjson en "$1" --argjson m "$2" '{defaults: {allowedCommitSigners: ["alice@example.com"], githubMerge: {enabled: false, mode: "merger", allowedMergers: [], requiredApprovals: 0}},
    apps: {app: {githubMerge: {enabled: $en, allowedMergers: $m}}}}'
}
cls() { jq -cn --arg k "$1" --arg rc "${2:-none}" --arg h "${3:-${HEAD_SHA}}" '{head: $h, kind: $k, renderCheck: $rc, envs: [{fileClasses: ["values"]}], reason: "a test"}'; }
pr() { jq -cn --arg by "$1" --arg m "$2" --arg h "${HEAD_SHA}" '{head: {sha: $h}, merge_commit_sha: $m, merged_by: (if $by == "" then null else {login: $by} end), title: "Scale out", html_url: "https://example.invalid/pull/77"}'; }
comment() { # via head [user-type] [login]: the provenance gate's comment, with its hidden signature line
  jq -cn --arg via "$1" --arg h "$2" --arg t "${3:-Bot}" --arg l "${4:-glidepath-app[bot]}" \
    '{user: {type: $t, login: $l}, body: ("<!-- glidepath:gate:provenance -->\n### provenance\n<!-- glidepath:signature " + ({v: 1, path: "gitops-pr", via: $via, commit: $h, pr: 77} | tojson) + " -->")}'
}

# run [merged] [namespace] -> "rc verdict"; output in ${tmp}/stdout, ${tmp}/stderr
run() {
  rm -f "${tmp}/out/"* "${tmp}/slack/"* "${tmp}/slack-posted"
  [[ -z "${WEBHOOK:-}" ]] || printf '%s' "${WEBHOOK}" > "${tmp}/slack/slack-webhook-url"
  local wd; wd="$(mktemp -d)"
  ( cd "${wd}" && TMPDIR="${wd}" PATH="${tmp}/bin:${PATH}" PLATFORM_LIB="${tmp}/lib" GITHUB_TOKEN_BROKER_URL=x GIT_HOST=github.com \
      GUARDRAIL_MATRIX="$(cat "${tmp}/env-GUARDRAIL_MATRIX")" APPLICABILITY_JQ="$(cat "${tmp}/env-APPLICABILITY_JQ")" \
      CLASSIFICATION_API_URL="$(cat "${tmp}/env-CLASSIFICATION_API_URL")" NA_TOKEN_PATH="${tmp}/na-token" \
      REPO_URL="https://github.com/o/gitops-app.git" PR_NUMBER=77 MERGED="${1:-true}" NAMESPACE="${2:-app-app-cicd}" CATALOG_NAMESPACE=platform-catalog \
      EVIDENCE_LOGINS="${EVIDENCE_LOGINS-glidepath-app[bot]}" WEB_FLOW_KEYRING="${tmp}/web-flow.gpg" SLACK_OUT="${tmp}/slack-posted" \
      bash "${tmp}/script.sh" >"${tmp}/stdout" 2>"${tmp}/stderr" )
  printf '%s %s' "$?" "$(cat "${tmp}/out/verdict" 2>/dev/null)"
}
check() { [[ "$2" == $3 ]] || { echo "FAIL $1: got '$2' want '$3'"; [[ -s "${tmp}/stderr" ]] && sed 's/^/    /' "${tmp}/stderr" | tail -5; fail=1; }; }
bypass_why() { grep -o 'BYPASS DETECTED.*' "${tmp}/stderr" | sed 's/.*needs: //'; }

export API_COMMENTS_P2 API_COMMENTS_P3 CLS CLS_DOWN API_PR API_COMMENTS POLICY WEBHOOK
CLS="$(cls config)"; CLS_DOWN=""; WEBHOOK=""
API_PR="$(pr jfillman "${S}")"; API_COMMENTS="[$(comment reviewed-merge "${HEAD_SHA}")]"; POLICY="$(policy true '["jfillman"]')"

# --- out of scope: nothing to judge ---------------------------------------------------------------------------------------------
check "a PR closed without merging is not judged" "$(run false)" "0 not-config"
check "a namespace that is not an app's -cicd namespace is not judged" "$(run true some-other-ns)" "0 not-config"
CLS="$(cls image-release)"
check "an image release is not judged here (its app commit was verified before the merge)" "$(run)" "0 not-config"
CLS="$(cls rollback)"
check "a rollback is not judged here" "$(run)" "0 not-config"
CLS="$(cls no-op)"
check "a no-op is not judged here" "$(run)" "0 not-config"
CLS="$(cls future-kind)"
check "an unknown kind is judged as an image release: not judged here" "$(run)" "0 not-config"
CLS="$(cls config required)"
check "a config change whose images only a render can show is judged as an image release: not judged here" "$(run)" "0 not-config"
CLS="$(cls config none 4444444444444444444444444444444444444444)"
check "a classification of another head is no answer: not judged here (fail closed)" "$(run)" "0 not-config"
CLS=""
check "no classification (404) is judged as an image release: not judged here" "$(run)" "0 not-config"
CLS="$(cls config)"; CLS_DOWN=1
check "glidepath-api unreachable is judged as an image release: not judged here" "$(run)" "0 not-config"
CLS_DOWN=""

# --- a config change merged on its signatures --------------------------------------------------------------------------------
API_COMMENTS="[$(comment gitsign "${HEAD_SHA}")]"
check "every commit was gitsign-verified before the merge: nothing left to check" "$(run)" "0 gitsign"
API_PR="$(pr stranger "${H}")"
check "...even for a merge by someone else (the signatures were the proof)" "$(run)" "0 gitsign"

# --- a config change merged on its reviews -----------------------------------------------------------------------------------
API_PR="$(pr jfillman "${S}")"; API_COMMENTS="[$(comment reviewed-merge "${HEAD_SHA}")]"
check "a reviewed merge by an allowed merger, signed by GitHub's key: ok" "$(run)" "0 ok"
check "the log says the key" "$(grep -c 'web-flow signature verified (key B5690EEEBB952194)' "${tmp}/stdout")" "1"
API_PR="$(pr JFillman "${S}")"
check "merger logins compare case-insensitively" "$(run)" "0 ok"
API_PR="$(pr stranger "${S}")"; WEBHOOK=https://hooks.example.invalid/x
check "a merge by someone not in allowedMergers is a bypass" "$(run)" "0 bypass"
check "and says why" "$(bypass_why)" "merged by stranger, not in allowedMergers for app"
check "and alerts Slack" "$(jq -r '.attachments[0].blocks[0].text.text' "${tmp}/slack-posted" 2>/dev/null)" "*Config change merged without provenance"
WEBHOOK=""
check "with no webhook it warns and still exits 0 with the bypass verdict" "$(run) $(grep -c 'could not alert Slack' "${tmp}/stderr")" "0 bypass 1"
API_PR="$(pr "" "${S}")"
check "a PR with no merged_by is a bypass" "$(run)" "0 bypass"
API_PR="$(pr jfillman "${H}")"
check "an unsigned merge commit is a bypass" "$(run)" "0 bypass"
check "and says the signature" "$(bypass_why)" "*no single valid signature*"
API_PR="$(pr jfillman "${ROGUE}")"
check "a merge commit signed by an unknown key is a bypass" "$(run)" "0 bypass"
check "and names the key" "$(bypass_why)" "*does not verify against GitHub's web-flow keys*"
API_PR="$(pr jfillman "")"
check "a PR that records no merge commit is a bypass" "$(run)" "0 bypass"
check "and says so" "$(bypass_why)" "*the PR records no merge commit*"
API_PR="$(pr jfillman "0000000000000000000000000000000000000000")"
check "a merge commit that cannot be fetched is a bypass" "$(run)" "0 bypass"
API_PR="$(pr stranger "${H}")"
check "two problems are both named" "$(run) $(bypass_why)" "0 bypass merged by stranger, not in allowedMergers for app; *"

# --- evidence that cannot be trusted is read as a reviewed merge (the stricter check) --------------------------------------
API_PR="$(pr stranger "${S}")"
API_COMMENTS='[]'
check "no provenance comment: judged as a reviewed merge, and this merger is not allowed" "$(run)" "0 bypass"
API_COMMENTS="[$(comment gitsign "${HEAD_SHA}" User)]"
check "a gitsign line in a person's comment is not evidence" "$(run)" "0 bypass"
API_COMMENTS="[$(comment gitsign "${HEAD_SHA}" Bot some-other-app[bot])]"
check "a gitsign line from another bot (not the platform's App) is not evidence" "$(run)" "0 bypass"
API_COMMENTS="[$(comment gitsign 4444444444444444444444444444444444444444)]"
check "a gitsign line for another head is not evidence" "$(run)" "0 bypass"
API_COMMENTS='[{"user":{"type":"Bot"},"body":"<!-- glidepath:signature {\"v\":1,\"path\":\"gitops-pr\",\"via\":\"gitsign\"} -->"}]'
check "a signature line outside the provenance gate's comment is not evidence" "$(run)" "0 bypass"
API_COMMENTS='[{"user":{"type":"Bot"},"body":"<!-- glidepath:gate:provenance -->\n<!-- glidepath:signature {not json} -->"}]'
check "a line that cannot be read is not evidence" "$(run)" "0 bypass"
API_COMMENTS="[$(comment gitsign 4444444444444444444444444444444444444444),$(comment reviewed-merge "${HEAD_SHA}")]"
API_PR="$(pr jfillman "${S}")"
check "the line for this head is the one that counts" "$(run)" "0 ok"

EVIDENCE_LOGINS="" API_COMMENTS="[$(comment gitsign "${HEAD_SHA}")]" API_PR="$(pr stranger "${S}")"
check "with no platform App login configured no comment is evidence (fail closed)" "$(run)" "0 bypass"
unset EVIDENCE_LOGINS
API_PR="$(pr jfillman "${S}")"
API_COMMENTS="[$(comment reviewed-merge "${HEAD_SHA}")]"

# comment pagination: the provenance comment can be past the first 100 comments
filler() { jq -cn '[range(0;100) | {user: {type: "User", login: "someone"}, body: "chatter"}]'; }
API_PR="$(pr stranger "${S}")"
API_COMMENTS="$(filler)"; API_COMMENTS_P2="[$(comment gitsign "${HEAD_SHA}")]"
check "gitsign evidence on page 2 is found (no false bypass for a merger who is not on the list)" "$(run)" "0 gitsign"
API_COMMENTS_P2="$(filler)"; API_COMMENTS_P3="[$(comment gitsign "${HEAD_SHA}")]"
check "gitsign evidence on page 3 is found" "$(run)" "0 gitsign"
API_COMMENTS_P2=FAIL
check "a comment page that cannot be read fails the task (never read as no evidence)" "$(run)" "1 "
API_COMMENTS="$(filler)"; API_COMMENTS_P2="[]"; API_COMMENTS_P3="[]"
check "no evidence on any page keeps the stricter fallback (a bypass for this merger)" "$(run)" "0 bypass"
unset API_COMMENTS_P2 API_COMMENTS_P3
API_PR="$(pr jfillman "${S}")"; API_COMMENTS="[$(comment reviewed-merge "${HEAD_SHA}")]"

# --- policy ---------------------------------------------------------------------------------------------------------------------
POLICY="$(policy false '["jfillman"]')"
check "the GitHub-merge path off: a merge on reviews alone is a bypass" "$(run)" "0 bypass"
check "and says the path is off" "$(bypass_why)" "the GitHub-merge path is off for app*"
POLICY="$(policy true '[]')"
check "an empty merger list: nobody may merge, a bypass" "$(run)" "0 bypass"
POLICY=''
check "a missing policy fails the task (it cannot decide)" "$(run)" "1 "

[ $fail -eq 0 ] && echo ok || exit 1
