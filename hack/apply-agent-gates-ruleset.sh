#!/usr/bin/env bash
# The "Glidepath App Checks" GitHub ruleset for an app repo: the required status checks on its default branch, the
# agent gates (docs/admin/agent-gates.md) and `Glidepath / cicd-validate-` (docs/admin/contract.md). Gitops repos carry
# the agent gates in their guardrail ruleset instead (hack/apply-guardrail-ruleset.sh builds it from releaseGuardrails),
# so this script is for app repos only and refuses a gitops-* name. That holds in both gate modes (gates.mode, GO-4/GO-5): the
# orchestrated `gates-` file set exists only in gitops repositories, so an app repo keeps .tekton/pull-request-agent-gates.yaml
# either way, and the guardrail script's --mode orchestrated binds a gitops repository's agent gate (see its header). If this
# script is pointed at a repository that carries pull-request-gates.yaml instead, it says so rather than "run its resync".
#
# Which agent gates (C-7): by default `Glidepath / agent-gates-`, the without-Clearance guardrail. With -f VALUES (the
# cluster's catalog values, as hack/apply-guardrail-ruleset.sh takes them) that set agentGates.clearanceUrl and
# agentGates.clearanceChecks, the Clearance GitHub App's `Clearance / agent-identity` and `Clearance / agent-scope`
# instead, under the App's id (agentGates.clearanceAppId or --clearance-app-id), and no .tekton/pull-request-agent-gates.yaml
# is needed (or wanted: onboarding removes it). Run it BEFORE that removal, or after it the old check is required
# and never reports (docs/admin/agent-gates.md, Migration).
#
#   hack/apply-agent-gates-ruleset.sh --dry-run [-f VALUES]... OWNER/REPO...   print the JSON that would be sent
#   hack/apply-agent-gates-ruleset.sh [-f VALUES]... OWNER/REPO...             create the ruleset (or update it by name)
#
# Nothing else is required: no reviews, no other checks, so a person's workflow on the app repo is unchanged (their
# PR passes both checks in seconds: not an agent, cicd.yaml unchanged). A check is required only when the repo has
# its .tekton/pull-request-<check>.yaml (onboarding delivers them): a required check that nothing ever reports would
# block every PR. agent-gates- is required; without cicd-validate's file the script says so and leaves that check out,
# so re-run it after the repo's next onboarding resync.
# Until 2026-10-31 the ruleset was named "Glidepath Agent Gates" (one check); that name is updated in place.
# Options: -f VALUES (repeatable), --clearance-app-id ID, --integration-id ID (default 4461953, the Pipelines as Code app), --app-name NAME (default Glidepath: the
# cluster's PaC application-name, catalog pipelinesAsCode.applicationName). Needs gh (admin on the repo) and jq.
set -euo pipefail
integration=4461953; app_name=Glidepath; clearance_app_id=""; dry=0; repos=(); extra_values=()
here="$(cd "$(dirname "$0")/.." && pwd)"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) dry=1;;
    --integration-id) integration="$2"; shift;;
    --app-name) app_name="$2"; shift;;
    -f|--values) extra_values+=("$2"); shift;;
    --clearance-app-id) clearance_app_id="$2"; shift;;
    *) repos+=("$1");;
  esac; shift
done
[[ ${#repos[@]} -gt 0 ]] || { echo "usage: $0 [--dry-run] [-f VALUES]... [--clearance-app-id ID] [--integration-id ID] [--app-name NAME] OWNER/REPO..." >&2; exit 2; }
NAME="Glidepath App Checks"
OLD_NAME="Glidepath Agent Gates"
merged="$(yq -o=json ea '. as $item ireduce ({}; . * $item)' "${here}/charts/glidepath-catalog/values.yaml" ${extra_values[@]+"${extra_values[@]}"})"
cc_on="$(jq -r '((.agentGates.clearanceUrl // "") != "") and ((.agentGates.clearanceChecks // false) == true)' <<<"${merged}")"
cc_app_id="${clearance_app_id:-$(jq -r '.agentGates.clearanceAppId // ""' <<<"${merged}")}"
if [[ "${cc_on}" == true && ! "${cc_app_id}" =~ ^[0-9]+$ ]]; then
  echo "error: agentGates.clearanceChecks is on but the Clearance App's GitHub App id is not set: give agentGates.clearanceAppId in the values (-f) or --clearance-app-id" >&2; exit 2
fi
# ruleset_body <check>... : the ruleset JSON with these checks required. A PaC check is a bare name (the PaC
# application's "<app_name> / <name>-"); one containing " / " is another App's exact check-run name, under the Clearance
# App's id.
ruleset_body() {
  jq -n --arg name "${NAME}" --arg p "${app_name} / " --argjson id "${integration}" --arg ccid "${cc_app_id:-0}" --args '{
    name: $name, target: "branch", enforcement: "active",
    conditions: {ref_name: {include: ["~DEFAULT_BRANCH"], exclude: []}},
    bypass_actors: [],
    rules: [{type: "required_status_checks", parameters: {strict_required_status_checks_policy: false,
      do_not_enforce_on_create: true,
      required_status_checks: [$ARGS.positional[]
        | if contains(" / ") then {context: ., integration_id: ($ccid | tonumber)}
          else {context: ($p + . + "-"), integration_id: $id} end]}}]}' "$@"
}
for repo in "${repos[@]}"; do
  [[ "${repo#*/}" != gitops-* ]] || { echo "${repo}: a gitops repo gets agent-gates- from its guardrail ruleset, in fan-out and in orchestrated mode alike (hack/apply-guardrail-ruleset.sh [--mode orchestrated --platform-app-id ID])" >&2; exit 2; }
  if [[ "${cc_on}" == true ]]; then checks=("Clearance / agent-identity" "Clearance / agent-scope"); else checks=(agent-gates); fi
  if [[ ${dry} -eq 1 ]]; then
    checks+=(cicd-validate)
    echo "# ${repo}"; ruleset_body "${checks[@]}" | jq .; continue
  fi
  if [[ "${cc_on}" != true ]]; then
    gh api "repos/${repo}/contents/.tekton/pull-request-agent-gates.yaml" --silent 2>/dev/null \
      || { if gh api "repos/${repo}/contents/.tekton/pull-request-gates.yaml" --silent 2>/dev/null; then
             echo "${repo}: no .tekton/pull-request-agent-gates.yaml, but it has .tekton/pull-request-gates.yaml (the orchestrated gitops file set): this is a gitops repository, whose agent gate comes from its guardrail ruleset (hack/apply-guardrail-ruleset.sh --mode orchestrated); this script is for app repos" >&2
           else echo "${repo}: no .tekton/pull-request-agent-gates.yaml (run its onboarding resync first)" >&2; fi; exit 1; }
  fi
  if gh api "repos/${repo}/contents/.tekton/pull-request-cicd-validate.yaml" --silent 2>/dev/null; then checks+=(cicd-validate)
  else echo "${repo}: no .tekton/pull-request-cicd-validate.yaml yet, so cicd-validate- is not required; re-run after its onboarding resync" >&2; fi
  body="$(ruleset_body "${checks[@]}")"
  id="$(gh api "repos/${repo}/rulesets" --jq ".[]|select(.name==\"${NAME}\" or .name==\"${OLD_NAME}\")|.id" 2>/dev/null | head -1 || true)"
  if [[ -n "${id}" ]]; then gh api -X PUT "repos/${repo}/rulesets/${id}" --input - <<<"${body}" >/dev/null && echo "updated ${repo} (#${id}): ${checks[*]}"
  else gh api -X POST "repos/${repo}/rulesets" --input - <<<"${body}" >/dev/null && echo "created ${repo}: ${checks[*]}"; fi
done
