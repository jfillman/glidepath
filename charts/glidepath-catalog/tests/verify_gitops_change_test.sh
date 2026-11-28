#!/usr/bin/env bash
# Runs verify-gitops-change.yaml's real script (CG-5, docs/admin/commit-signing.md "A config change") against recorded commits
# (fixtures/commits). Stubbed: the GitHub API (curl), kubectl (the two ConfigMaps), the token helper, `git fetch` (loads a fixture
# object instead of the network) and gitsign (its Sigstore verification needs the network; a stub passes only the SHAs in
# GITSIGN_OK and records the identity regexp it was given).
# Every decision path has a negative case: an unsigned or wrongly signed commit, a path that is off, an empty allowlist, a missing
# or stale approval, the author's own approval, strict mode, a PR that moved, one that GitHub lists only in part, and no policy.
# Needs helm, python3 (pyyaml), jq, git. Usage: charts/glidepath-catalog/tests/verify_gitops_change_test.sh
set -u
cd "$(dirname "$0")/../../.."
fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
fixtures="$(pwd)/charts/glidepath-catalog/tests/fixtures/commits"

helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml --show-only templates/tasks/verify-gitops-change.yaml \
  | python3 -c "import sys,yaml; print(yaml.safe_load(sys.stdin.read())['spec']['steps'][0]['script'])" \
  | sed "s#\$(results.signature-path.path)#${tmp}/out/path#; s#\$(results.signature-detail.path)#${tmp}/out/detail#; s#\$(results.findings-summary.path)#${tmp}/out/summary#; s#\$(results.proposer.path)#${tmp}/out/proposer#; s#\$(results.proposer-kind.path)#${tmp}/out/proposer-kind#" > "${tmp}/script.sh"
grep -q '\$(results' "${tmp}/script.sh" && { echo "FAIL: an unreplaced result path in the script"; exit 1; }

mkdir -p "${tmp}/lib" "${tmp}/bin" "${tmp}/out"
echo 'github_app_installation_token() { echo faketoken; }' > "${tmp}/lib/github-app.sh"
echo ':' > "${tmp}/lib/retry.sh"

cat > "${tmp}/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="${!#}"
case "${url}" in
  */repos/o/gitops-app/commits/*/pulls) printf '%s' "${API_COMMIT_PULLS}" ;;
  */repos/o/gitops-app/pulls/77/commits*page=1) printf '%s' "${API_COMMITS}" ;;
  */repos/o/gitops-app/pulls/77/commits*) printf '%s' '[]' ;;
  */repos/o/gitops-app/pulls/77/reviews*page=1) printf '%s' "${API_REVIEWS}" ;;
  */repos/o/gitops-app/pulls/77/reviews*page=2*) printf '%s' "${API_REVIEWS_P2:-[]}" ;;
  */repos/o/gitops-app/pulls/77/reviews*page=3*) printf '%s' "${API_REVIEWS_P3:-[]}" ;;
  */repos/o/gitops-app/pulls/77/reviews*) printf '%s' '[]' ;;
  */repos/o/gitops-app/pulls/77) printf '%s' "${API_PR}" ;;
  *) echo "curl stub: unexpected URL ${url}" >&2; exit 22 ;;
esac
STUB
cat > "${tmp}/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"configmap release-signing-policy"*) printf '%s' "${POLICY}" ;;
  *"configmap app-policy-config"*) [[ -n "${APP_CONFIG}" ]] && printf '%s' "${APP_CONFIG}" || exit 1 ;;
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
cat > "${tmp}/bin/gitsign" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${tmp}/gitsign-calls"
grep -qw -- "\${!#}" <<<"\${GITSIGN_OK:-}" && exit 0
echo "gitsign stub: \${!#} not signed by an allowed signer" >&2; exit 1
STUB
chmod +x "${tmp}/bin/"*

G=6872b86214c333ddfdaeadbd27b042f7b1b84af8   # a recorded gitsign-signed commit
H=4922bf52856b1b9df64d40ffcebc6a4911ff665a   # unsigned
S=4416b513b49a5170c26232f0197a3f7f1c907d31   # web-flow signed (a squash)
SIGNERS='["alice@example.com","bob+ci@example.com"]'
policy() { # enabled mode mergers-json approvals [signers-json]
  jq -cn --argjson en "$1" --arg mode "$2" --argjson m "$3" --argjson a "$4" --argjson s "${5:-${SIGNERS}}" \
    '{defaults: {allowedCommitSigners: $s, githubMerge: {enabled: false, mode: "merger", allowedMergers: [], requiredApprovals: 0}},
      apps: {app: {githubMerge: {enabled: $en, mode: $mode, allowedMergers: $m, requiredApprovals: $a}}}}'
}
commits_of() { # shas... -> the API's commit list, oldest first
  local out="[]" s; for s in "$@"; do out="$(jq -c --arg s "${s}" '. + [{sha: $s, commit: {message: "Change replicas"}}]' <<<"${out}")"; done; printf '%s' "${out}"
}
pr_of() { # head author [type] [commits]
  jq -cn --arg h "$1" --arg a "$2" --arg t "${3:-User}" --argjson n "${4:-1}" '{number: 77, head: {sha: $h}, user: {login: $a, type: $t}, commits: $n}'
}
review() { jq -cn --arg u "$1" --arg s "$2" --arg c "$3" --arg t "$4" '{user: {login: $u}, state: $s, commit_id: $c, submitted_at: $t}'; }

# run <head> -> "rc|path|last FAIL line"; the case's other inputs come from the environment.
run() {
  rm -f "${tmp}/out/"* "${tmp}/gitsign-calls"
  local wd; wd="$(mktemp -d)"
  ( cd "${wd}" && TMPDIR="${wd}" PATH="${tmp}/bin:${PATH}" PLATFORM_LIB="${tmp}/lib" GITHUB_TOKEN_BROKER_URL=x \
      REPO_URL="https://github.com/o/gitops-app.git" REVISION="$1" PR_NUMBER="${PRN}" \
      APP_NAMESPACE=app-app-cicd APP_NAME=app CATALOG_NAMESPACE=platform-catalog AGENT_LOGINS="hangar-autopilot-agents[bot]" \
      bash "${tmp}/script.sh" >"${tmp}/stdout" 2>"${tmp}/stderr" )
  local rc=$?
  printf '%s|%s|%s' "${rc}" "$(cat "${tmp}/out/path" 2>/dev/null)" "$(grep -E '^FAIL' "${tmp}/stderr" | tail -1)"
}
check() { [[ "$2" == $3 ]] || { echo "FAIL $1: got '$2' want '$3'"; [[ -s "${tmp}/stderr" ]] && sed 's/^/    /' "${tmp}/stderr" | tail -5; fail=1; }; }

export API_REVIEWS_P2 API_REVIEWS_P3 API_COMMITS API_PR API_REVIEWS API_COMMIT_PULLS POLICY APP_CONFIG GITSIGN_OK PRN
API_REVIEWS='[]'; APP_CONFIG=''; GITSIGN_OK=''; API_COMMIT_PULLS='[{"number":77}]'; PRN=77

# --- 1. gitsign: every commit signed ------------------------------------------------------------------------------------------
POLICY="$(policy false merger '[]' 0)"; GITSIGN_OK="${G}"
API_COMMITS="$(commits_of "${G}")"; API_PR="$(pr_of "${G}" jfillman)"
check "a PR whose only commit is gitsign-signed passes by gitsign" "$(run "${G}")" "0|gitsign|"
check "the line is v1, path gitops-pr, via gitsign" "$(jq -r '"\(.v) \(.path) \(.via) \(.pr) \(.commits) \(.commit == "'"${G}"'")"' "${tmp}/out/detail")" "1 gitops-pr gitsign 77 1 true"
check "it names the verified signer taken from the certificate" "$(jq -r '.signers | length' "${tmp}/out/detail")" "1"
check "and records the proposer" "$(jq -r '"\(.proposer.login) \(.proposer.kind)"' "${tmp}/out/detail") $(cat "${tmp}/out/proposer") $(cat "${tmp}/out/proposer-kind")" "jfillman person jfillman person"
check "the line carries no -- (the comment marker would break)" "$(grep -c -e '--' "${tmp}/out/detail")" "0"
check "the detail ends at its closing brace" "$(tail -c1 "${tmp}/out/detail" | od -An -tx1 | tr -d ' \n')" "7d"
check "gitsign gets the escaped signer regexp" "$(cat "${tmp}/gitsign-calls")" "*alice@example\\\\.com|bob\\\\+ci@example\\\\.com*"
check "the summary says how it was verified" "$(cat "${tmp}/out/summary")" "provenance: gitops PR #77's 1 commit(s) verified via gitsign*proposed by jfillman (person)"

# a gitsign result is final only when EVERY commit passes
API_COMMITS="$(commits_of "${H}" "${G}")"; API_PR="$(pr_of "${G}" jfillman User 2)"
check "one unsigned commit fails while the GitHub-merge path is off, naming it" "$(run "${G}")" "1||FAIL: gitops PR #77 (app app): commit(s) not gitsign-signed by an allowed signer: ${H:0:12}; the GitHub-merge path is off for app*"
check "and writes no result" "$(ls "${tmp}/out" | grep -c -e path -e detail -e summary)" "0"
GITSIGN_OK="${G} ${H}"
check "every commit signed by an allowed signer passes" "$(run "${G}")" "0|gitsign|"
GITSIGN_OK=''
check "a commit whose signature gitsign rejects (wrong signer) fails" "$(run "${G}")" "1||FAIL: *not gitsign-signed by an allowed signer: ${H:0:12} ${G:0:12}*"
POLICY="$(policy false merger '[]' 0 '[]')"; GITSIGN_OK="${G} ${H}"
check "an empty signer list fails closed (the path is off)" "$(run "${G}")" "1||FAIL: gitops PR #77 (app app): the release-signing policy for app has no allowedCommitSigners entries; the GitHub-merge path is off*"
GITSIGN_OK=''

# --- 2. the reviewed merge ----------------------------------------------------------------------------------------------------
API_COMMITS="$(commits_of "${S}")"; API_PR="$(pr_of "${S}" jfillman User 1)"
POLICY="$(policy true merger '["jfillman","riley-roooo"]' 1)"
API_REVIEWS='[]'
check "one approval required, none given: fails" "$(run "${S}")" "1||FAIL: gitops PR #77: commit(s) not gitsign-signed*it has 0 qualifying approval(s) of its final head ${S:0:12} (); app requires 1, by allowed mergers other than its author jfillman"
API_REVIEWS="[$(review riley-roooo APPROVED "${S}" 2026-11-20T01:00:00Z)]"
check "an allowed reviewer's approval of the final head passes as a reviewed merge" "$(run "${S}")" "0|reviewed-merge|"
check "the line says via reviewed-merge with the approvers and policy" "$(jq -r '"\(.path) \(.via) \(.approvers | join(",")) \(.mode) \(.requiredApprovals) \(has("signers"))"' "${tmp}/out/detail")" "gitops-pr reviewed-merge riley-roooo merger 1 false"
check "the summary says the merge is checked after it lands" "$(cat "${tmp}/out/summary")" "*passes as a reviewed merge: approved by riley-roooo on its final head*checked after it lands*"
API_REVIEWS="[$(review RILEY-roooo APPROVED "${S}" 2026-11-20T01:00:00Z)]"
check "reviewer logins compare case-insensitively" "$(run "${S}")" "0|reviewed-merge|"
API_REVIEWS="[$(review riley-roooo APPROVED 2222222222222222222222222222222222222222 2026-11-20T01:00:00Z)]"
check "an approval of an earlier push does not count" "$(run "${S}")" "1||FAIL: *0 qualifying*"
API_REVIEWS="[$(review jfillman APPROVED "${S}" 2026-11-20T01:00:00Z)]"
check "the author's own approval does not count" "$(run "${S}")" "1||FAIL: *0 qualifying*"
API_REVIEWS="[$(review outsider APPROVED "${S}" 2026-11-20T01:00:00Z)]"
check "a reviewer not on the allowed list does not count" "$(run "${S}")" "1||FAIL: *0 qualifying*"
API_REVIEWS="[$(review riley-roooo APPROVED "${S}" 2026-11-20T01:00:00Z),$(review riley-roooo CHANGES_REQUESTED "${S}" 2026-11-20T02:00:00Z)]"
check "a later request for changes withdraws the approval" "$(run "${S}")" "1||FAIL: *0 qualifying*"
API_REVIEWS="[$(review riley-roooo APPROVED "${S}" 2026-11-20T01:00:00Z),$(review riley-roooo COMMENTED "${S}" 2026-11-20T02:00:00Z)]"
check "a later comment leaves the approval standing" "$(run "${S}")" "0|reviewed-merge|"
API_REVIEWS="[$(review riley-roooo DISMISSED "${S}" 2026-11-20T01:00:00Z)]"
check "a dismissed review does not count" "$(run "${S}")" "1||FAIL: *0 qualifying*"
POLICY="$(policy true merger '["jfillman","riley-roooo"]' 2)"; API_REVIEWS="[$(review riley-roooo APPROVED "${S}" 2026-11-20T01:00:00Z)]"
check "two approvals required, one given: fails" "$(run "${S}")" "1||FAIL: *has 1 qualifying approval(s)*requires 2*"
POLICY="$(policy true merger '["jfillman","riley-roooo"]' 0)"; APP_CONFIG='{"data":{"github-merge-mode":"","github-merge-required-approvals":"1"}}'; API_REVIEWS='[]'
check "cicd.yaml can raise the approval count" "$(run "${S}")" "1||FAIL: *requires 1*"
APP_CONFIG=''
check "with no approval required the PR passes at PR time (the merge is checked after it lands)" "$(run "${S}")" "0|reviewed-merge|"
check "and the summary says no approval was required" "$(cat "${tmp}/out/summary")" "*no approval required for app*"
POLICY="$(policy true merger '[]' 1)"
check "an empty merger list fails closed" "$(run "${S}")" "1||FAIL: gitops PR #77: *no githubMerge.allowedMergers entries*"
POLICY="$(policy false merger '["jfillman","riley-roooo"]' 1)"; API_REVIEWS="[$(review riley-roooo APPROVED "${S}" 2026-11-20T01:00:00Z)]"
check "an approval cannot stand in for signatures while the GitHub-merge path is off" "$(run "${S}")" "1||FAIL: *the GitHub-merge path is off for app*"
POLICY="$(policy true strict '["jfillman","riley-roooo"]' 1)"
check "strict mode needs every commit gitsign-signed: an approval is not enough" "$(run "${S}")" "1||FAIL: gitops PR #77: strict mode (app app) needs every commit gitsign-signed*"
POLICY="$(policy true merger '["jfillman","riley-roooo"]' 1)"; APP_CONFIG='{"data":{"github-merge-mode":"strict"}}'
check "cicd.yaml can tighten merger to strict" "$(run "${S}")" "1||FAIL: *strict mode*"
APP_CONFIG='{"data":{"github-merge-enabled":"true"}}'; POLICY="$(policy false merger '["jfillman","riley-roooo"]' 1)"
check "cicd.yaml cannot turn the path on" "$(run "${S}")" "1||FAIL: *the GitHub-merge path is off for app*"
APP_CONFIG=''
POLICY="$(policy true sloppy '["jfillman"]' 0)"
check "an unknown mode fails closed" "$(run "${S}")" "1||FAIL: release-signing policy for app: githubMerge.mode 'sloppy' is not merger or strict"
POLICY="$(policy true merger '["jfillman"]' '"x"')"
check "a requiredApprovals that is not a number fails closed" "$(run "${S}")" "1||FAIL: release-signing policy for app: githubMerge.requiredApprovals*"

# review pagination: the approvals are read to the end, and 300 reviews (a full third page) cannot be, so that fails closed
POLICY="$(policy true merger '["jfillman","riley-roooo"]' 1)"; API_COMMITS="$(commits_of "${S}")"; API_PR="$(pr_of "${S}" jfillman User 1)"
noise() { jq -cn --arg c "${S}" --argjson n "$1" '[range(0;$n) | {user: {login: ("outsider-\(.)")}, state: "COMMENTED", commit_id: $c, submitted_at: "2026-11-20T00:00:00Z"}]'; }
API_REVIEWS="$(jq -c --argjson a "[$(review riley-roooo APPROVED "${S}" 2026-11-20T01:00:00Z)]" '$a + .' <<<"$(noise 99)")"; API_REVIEWS_P2="$(noise 100)"; API_REVIEWS_P3="$(noise 99)"
check "299 reviews with an early qualifying approval pass" "$(run "${S}")" "0|reviewed-merge|"
API_REVIEWS_P3="$(noise 100)"
check "300 reviews (a full third page) fail closed even with a qualifying approval" "$(run "${S}")" "1||FAIL: gitops PR #77 has 300 or more reviews*"
API_REVIEWS_P3="$(jq -c --argjson w "[$(review riley-roooo CHANGES_REQUESTED "${S}" 2026-11-20T02:00:00Z)]" '. + $w' <<<"$(noise 99)")"
check "a withdrawal as review 300 is read (299 + it is still on page 3, which is full: fail closed)" "$(run "${S}")" "1||FAIL: *300 or more reviews*"
API_REVIEWS_P3='[]'; API_REVIEWS_P2="$(jq -c --argjson w "[$(review riley-roooo CHANGES_REQUESTED "${S}" 2026-11-20T02:00:00Z)]" '. + $w' <<<"$(noise 99)")"
check "a withdrawal on page 2 is read: the approval is gone" "$(run "${S}")" "1||FAIL: *0 qualifying*"
API_REVIEWS_P2='[]'; API_REVIEWS_P3='[]'

# a mix: some commits gitsign-signed, one not, approved: passes by review
POLICY="$(policy true merger '["jfillman","riley-roooo"]' 1)"; API_COMMITS="$(commits_of "${G}" "${S}")"; API_PR="$(pr_of "${S}" jfillman User 2)"; GITSIGN_OK="${G}"
API_REVIEWS="[$(review riley-roooo APPROVED "${S}" 2026-11-20T01:00:00Z)]"
check "a PR with one signed and one unsigned commit passes only by its review" "$(run "${S}")" "0|reviewed-merge|"
GITSIGN_OK=''

# --- 3. the policy and the PR itself ------------------------------------------------------------------------------------------
API_COMMITS="$(commits_of "${G}")"; API_PR="$(pr_of "${G}" jfillman)"; GITSIGN_OK="${G}"
POLICY=''
check "a missing policy fails closed" "$(run "${G}")" "1||FAIL: release-signing-policy in platform-catalog has no policy.json*"
POLICY="$(policy false merger '[]' 0)"
check "a head that moved is refused (this run is for an earlier push)" "$(run "${H}")" "1||FAIL: PR #77's head is ${G:0:12}, not ${H:0:12}*"
API_PR="$(pr_of "${G}" jfillman User 400)"
check "more than 250 commits fail closed" "$(run "${G}")" "1||FAIL: PR #77 has 400 commits; GitHub lists only 250*"
API_PR="$(pr_of "${G}" jfillman User 3)"
check "GitHub listing part of the commits fails closed" "$(run "${G}")" "1||FAIL: PR #77: GitHub lists 1 of its 3 commits*"
API_PR="$(pr_of "${G}" jfillman User 1)"; API_COMMITS='[]'
check "a PR with no commits listed fails" "$(run "${G}")" "1||FAIL: PR #77: GitHub lists no commits*"
API_COMMITS="$(commits_of "${G}" "${H}")"; API_PR="$(pr_of "${G}" jfillman User 2)"
check "a listing whose last commit is not the head fails" "$(run "${G}")" "1||FAIL: PR #77: the last commit listed is not its head*"
API_COMMITS="$(commits_of "${G}")"; API_PR="$(pr_of "${G}" jfillman)"
PRN='{{ pull_request_number }}'
check "a /retest's template text is resolved to the PR from the commit" "$(run "${G}")" "0|gitsign|"
API_COMMIT_PULLS='[]'
check "a /retest with no PR for the commit fails (a config change is judged on its PR)" "$(run "${G}")" "1||FAIL: no pull request carries ${G:0:12}*"
API_COMMIT_PULLS='[{"number":77}]'; PRN=77
API_PR="$(jq -c 'del(.user)' <<<"${API_PR}")"
check "a PR with no author login fails" "$(run "${G}")" "1||FAIL: PR #77 has no author login"
API_PR="$(pr_of "${G}" jfillman)"

# --- 4. the proposer's kind -----------------------------------------------------------------------------------------------------
kind_of() { run "${G}" >/dev/null; printf '%s %s' "$(cat "${tmp}/out/proposer")" "$(cat "${tmp}/out/proposer-kind")"; }
API_PR="$(pr_of "${G}" "hangar-autopilot-agents[bot]" Bot)"
check "the agents' own login is an agent" "$(kind_of)" "hangar-autopilot-agents\[bot\] agent"
API_PR="$(pr_of "${G}" "some-app[bot]" Bot)"
check "another bot is a bot" "$(kind_of)" "some-app\[bot\] bot"
API_PR="$(pr_of "${G}" "Hangar-Autopilot-Agents[bot]" Bot)"
check "the agents' login compares case-insensitively" "$(kind_of)" "Hangar-Autopilot-Agents\[bot\] agent"
API_PR="$(pr_of "${G}" jfillman)"
API_COMMITS="$(jq -cn --arg s "${G}" '[{sha: $s, commit: {message: "Scale out\n\nHangar-Run: r-123"}}]')"
check "a person's PR carrying Hangar-* trailers is an agent's" "$(kind_of)" "jfillman agent"
API_COMMITS="$(jq -cn --arg s "${G}" '[{sha: $s, commit: {message: "Scale out\n\nHangar-Reviewed: yes please"}}]')"
check "a trailer that is not one of the agent trailers leaves a person a person" "$(kind_of)" "jfillman person"

[ $fail -eq 0 ] && echo ok || exit 1
