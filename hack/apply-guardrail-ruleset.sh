#!/usr/bin/env bash
# Generates the "Glidepath Guardrail Checks" GitHub ruleset from releaseGuardrails (the single source of truth for
# which gates exist) and applies it to one or more gitops repos. See docs/admin/github-ruleset.md.
#
#   hack/apply-guardrail-ruleset.sh --dry-run OWNER/REPO...           print the JSON that would be sent
#   hack/apply-guardrail-ruleset.sh OWNER/REPO...                     create the ruleset (or update it by name)
#   hack/apply-guardrail-ruleset.sh --mode orchestrated --platform-app-id ID [--dry-run] OWNER/REPO...
#
# Mode (GO-5, docs/admin/release-guardrails.md "Switching modes"): `fanout` (the default) requires each gate's check from
# the Pipelines as Code App, as it always has. `orchestrated` requires the same check names (`Glidepath / <gate>-`) but
# from the platform GitHub App, which posts them when the repository runs `gates-` (pull-request-gates.yaml). The platform
# App's id is --platform-app-id or $GLIDEPATH_PLATFORM_APP_ID (never kept in this repository); the Clearance checks keep
# the Clearance App's id in both modes.
#
# The guard (GO-5): before anything is applied - in a dry run too - the script reads the repository's default branch's
# `.tekton/` through the GitHub API (GET calls only) and refuses, exit 3, a ruleset those files cannot report: an
# orchestrated ruleset on a repository still carrying the per-gate files, a fan-out ruleset on one carrying
# pull-request-gates.yaml, a required gate's file missing, a trigger that is not the current one (CG-8), a generateName
# that would name the check differently, or any read that fails or comes back short (it fails closed: no answer is never
# "no files, fine"). All repositories are checked before the first one is changed. There is no switch to skip it.
#
# Only gates with `required: true` (the default) become required status checks; a gate with required: false is
# advisory (its check is green by construction) and is left out, exactly as detect-bypass-merge leaves it out.
# -f FILE (repeatable) layers a cluster's catalog values on the chart default - the same releaseGuardrailOverrides
# map the catalog Application passes - so the ruleset matches what that cluster renders. For OWNER/gitops-<app>, a
# gate that file's releaseGuardrailOverridesByApp makes advisory for <app> (required: false) is left out of that
# repo's ruleset too: its check still runs and can be red, and the chart does not let it hold that app's release.
# sast, provenance and image-promotion are never dropped (the chart refuses them there).
# With promotion.enabled in the merged values, image-promotion is required too, as in the chart's effective registry
# (_helpers.tpl glidepath-catalog.guardrails): it has no releaseGuardrails entry because the fan-in starts it, not a
# .tekton file (ADR-0029, docs/admin/registries.md).
#
# C-7: with agentGates.clearanceUrl set and agentGates.clearanceChecks on, the agent gate is the Clearance GitHub
# App's two check runs (`Clearance / agent-identity`, `Clearance / agent-scope`), not Glidepath's `agent-gates-`: an
# entry with `check` is required under that exact name, with `agentGates.clearanceAppId` (or --clearance-app-id) as its
# integration_id. The script refuses to build such a ruleset without the id: a required check no App reports blocks
# every PR. Apply this ruleset BEFORE the onboarding resync removes .tekton/pull-request-agent-gates.yaml
# (docs/admin/agent-gates.md, Migration).
#
# Options: --approvals N (default 2; 0 for a lab), --bypass-app-id ID (repeatable: a GitHub App allowed to bypass, e.g.
# the one Crossplane's provider-github writes with), --integration-id ID (default 4461953, the Pipelines as Code app).
# Needs gh (admin on the repo), jq, yq. Rulesets on private repos need a paid GitHub plan; on the free plan the API
# answers 403 and nothing can be enforced (the detective `bypass-check` gate is then the only control).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
values="${here}/charts/glidepath-catalog/values.yaml"
approvals=2; integration=4461953; clearance_app_id=""; mode=fanout; platform_id="${GLIDEPATH_PLATFORM_APP_ID:-}"; dry=0; bypass=(); repos=(); extra_values=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) dry=1;;
    -f|--values) extra_values+=("$2"); shift;;
    --approvals) approvals="$2"; shift;;
    --integration-id) integration="$2"; shift;;
    --clearance-app-id) clearance_app_id="$2"; shift;;
    --mode) mode="$2"; shift;;
    --platform-app-id) platform_id="$2"; shift;;
    --bypass-app-id) bypass+=("$2"); shift;;
    *) repos+=("$1");;
  esac; shift
done
[[ ${#repos[@]} -gt 0 ]] || { echo "usage: $0 [--dry-run] [-f VALUES]... [--approvals N] [--clearance-app-id ID] [--bypass-app-id ID]... [--mode fanout|orchestrated --platform-app-id ID] OWNER/REPO..." >&2; exit 2; }
case "${mode}" in fanout|orchestrated) ;; *) echo "error: --mode must be fanout or orchestrated, not '${mode}'" >&2; exit 2;; esac
if [[ "${mode}" == orchestrated && ! "${platform_id}" =~ ^[0-9]+$ ]]; then
  echo "error: --mode orchestrated binds every gate check to the platform GitHub App: give its id with --platform-app-id (or GLIDEPATH_PLATFORM_APP_ID)" >&2; exit 2
fi

# Check names are "<pipelinesAsCode.applicationName> / <gate>-": PaC names the check-run after its application-name
# (the merged values' pipelinesAsCode.applicationName must equal the cluster's PaC ConfigMap) and the PipelineRun
# generateName, and every gate's generateName is "<gate>-" (see wait-for-release-guardrails.yaml). The required set is the chart's
# own rule (_helpers.tpl glidepath-catalog.guardrails): entry.required, default true, overridden by
# releaseGuardrailOverrides.<name>.required; a stub is always required (its check is always green).
# yq's `*` merge deep-merges maps and replaces lists, the same as Helm's values merge.
merged="$(yq -o=json ea '. as $item ireduce ({}; . * $item)' "${values}" ${extra_values[@]+"${extra_values[@]}"})"
cc_app_id="${clearance_app_id:-$(jq -r '.agentGates.clearanceAppId // ""' <<<"${merged}")}"
cc_on="$(jq -r '((.agentGates.clearanceUrl // "") != "") and ((.agentGates.clearanceChecks // false) == true)' <<<"${merged}")"
checks="$(jq --argjson id "${integration}" --arg mode "${mode}" --arg platform "${platform_id}" --arg ccid "${cc_app_id}" --argjson cc "${cc_on}" '
  ((.pipelinesAsCode.applicationName // "Glidepath") + " / ") as $p
  | (if $mode == "orchestrated" then ($platform | tonumber) else $id end) as $id
  | (.releaseGuardrailOverrides // {}) as $o
  | [.releaseGuardrails[]
      | . as $g
      | select(($g | has("clearanceChecks") | not) or $g.clearanceChecks == $cc)
      | (if ($g.status // "real") == "stub" then true
         elif (($o[$g.name] | type) == "object" and ($o[$g.name] | has("required"))) then $o[$g.name].required
         elif ($g | has("required")) then $g.required
         else true end) as $required
      | select($required)
      | if ($g.check // "") != "" then {context: $g.check, integration_id: ($ccid | tonumber? // null), gate: $g.name}
        else {context: ($p + $g.name + "-"), integration_id: $id, gate: $g.name} end]
  + (if .promotion.enabled == true
     then [{context: ($p + "image-promotion-"), integration_id: $id, gate: "image-promotion"}] else [] end)' <<<"${merged}")"
if jq -e 'any(.[]; .integration_id == null)' <<<"${checks}" >/dev/null; then
  echo "error: the Clearance App's checks are required (agentGates.clearanceChecks) but its GitHub App id is not set: give agentGates.clearanceAppId in the values (-f) or --clearance-app-id" >&2; exit 2
fi
bypass_json="$(printf '%s\n' "${bypass[@]:-}" | jq -R 'select(length>0) | {actor_id: (.|tonumber), actor_type: "Integration", bypass_mode: "always"}' | jq -s '.')"

repo_checks_for() { # OWNER/REPO -> the required checks (with .gate), without that app's per-app advisory gates
  local app="${1#*/}"
  if [[ "${app}" == gitops-* ]]; then app="${app#gitops-}"; else app=""; fi
  jq --arg app "${app}" --argjson merged "${merged}" '
    (($merged.releaseGuardrailOverridesByApp // {})[$app] // {}) as $a
    | [.[] | .gate as $g
        | select(($g | IN("sast", "provenance", "image-promotion"))
                 or (($a[$g] | type) != "object") or ($a[$g].required != false))]' <<<"${checks}"
}
body_for() { # OWNER/REPO -> the ruleset JSON, without that app's per-app advisory gates
  local repo_checks
  repo_checks="$(repo_checks_for "$1")"
  jq -n --argjson checks "${repo_checks}" --argjson approvals "${approvals}" --argjson bypass "${bypass_json}" '{
  name: "Glidepath Guardrail Checks", target: "branch", enforcement: "active",
  conditions: {ref_name: {include: ["~DEFAULT_BRANCH"], exclude: []}},
  bypass_actors: $bypass,
  rules: [
    {type: "deletion"}, {type: "non_fast_forward"},
    {type: "pull_request", parameters: {required_approving_review_count: $approvals, dismiss_stale_reviews_on_push: false, require_code_owner_review: false,
      required_reviewers: [], require_last_push_approval: ($approvals > 0), required_review_thread_resolution: false,
      allowed_merge_methods: ["merge","squash","rebase"]}},
    {type: "required_status_checks", parameters: {strict_required_status_checks_policy: false,
      do_not_enforce_on_create: true, required_status_checks: ($checks | map(del(.gate)))}}
  ]}'
}

# ---- the guard (GO-5): can this repository's default branch report the checks the ruleset would require?
tmpd="$(mktemp -d)"; trap 'rm -f "${tmpd}"/*; rmdir "${tmpd}" 2>/dev/null || true' EXIT
tpl="${here}/charts/glidepath-app/files/onboarding-templates"
trigger_key='pipelinesascode.tekton.dev/on-cel-expression'
# What the shipped templates say today: the trigger every gate file must carry (CG-8) and the fan-out file set.
current_trigger="$(yq -r ".metadata.annotations[\"${trigger_key}\"] // \"\"" "${tpl}/gitops-repo-orchestrated/pull-request-gates.yaml" 2>/dev/null || true)"
fanout_files="$(cd "${tpl}/gitops-repo" 2>/dev/null && for f in pull-request-*.yaml; do [[ "${f}" == pull-request-merged.yaml ]] || echo "${f}"; done)"
if [[ -z "${current_trigger}" || -z "${fanout_files}" ]]; then
  echo "error: cannot read the shipped gitops templates under ${tpl}; the guard cannot say what a repository's main should carry" >&2; exit 3
fi

# The branch that trigger starts on. The ruleset applies to the default branch, so the two must be the same branch.
trigger_branch="$(sed -nE 's/.*target_branch == "([^"]+)".*/\1/p' <<<"${current_trigger}")"
if [[ -z "${trigger_branch}" ]]; then
  echo "error: cannot tell from the shipped gate trigger which branch it covers: ${current_trigger}" >&2; exit 3
fi

guard_repo() { # OWNER/REPO: prints every reason to stderr and returns 1 when main cannot report the ruleset's checks
  local repo="$1" why=() info branch tree names f gate want size got have_gates=0 have_fan=() gen gen_got trig n
  branch=""
  if info="$(gh api "repos/${repo}" 2>"${tmpd}/err")"; then
    branch="$(jq -er '.default_branch | select(type == "string" and length > 0)' <<<"${info}" 2>/dev/null)" || branch=""; fi
  [[ -n "${branch}" ]] \
    || { echo "${repo}: refused: cannot read the repository's default branch (${mode} ruleset not applied): $(tr '\n' ' ' <"${tmpd}/err" 2>/dev/null)" >&2
         echo "  Fix: check that gh is signed in with read access to ${repo}, then run again. Nothing was applied." >&2; return 1; }
  tree="$(gh api "repos/${repo}/git/trees/${branch}:.tekton" 2>"${tmpd}/err")" \
    || { echo "${repo}: refused: cannot read .tekton/ on ${branch} (no such directory, or the read failed): $(tr '\n' ' ' <"${tmpd}/err" 2>/dev/null)" >&2
         echo "  A ruleset needs the files that report its checks. Run the repository's onboarding resync and merge it, or fix gh access, then run again. Nothing was applied." >&2; return 1; }
  if ! jq -e '(.tree | type) == "array"' <<<"${tree}" >/dev/null 2>&1; then
    echo "${repo}: refused: the answer for .tekton/ on ${branch} is not a file listing; treating it as unreadable. Nothing was applied." >&2; return 1; fi
  if [[ "$(jq -r '.truncated // false' <<<"${tree}")" != false ]]; then
    echo "${repo}: refused: GitHub truncated the .tekton/ listing on ${branch}, so the file set cannot be known. Nothing was applied." >&2; return 1; fi
  names="$(jq -r '.tree[] | select(.type == "blob") | .path' <<<"${tree}")"
  if grep -qx 'pull-request-gates.yaml' <<<"${names}"; then have_gates=1; fi
  [[ "${branch}" == "${trigger_branch}" ]] || why+=("the default branch is ${branch}, but the gates start only on pull requests to ${trigger_branch}, so the required checks would never report. Make ${trigger_branch} the repository's default branch first")
  while IFS= read -r f; do [[ -n "${f}" ]] && grep -qx "${f}" <<<"${names}" && have_fan+=("${f}"); done <<<"${fanout_files}"
  if [[ "${mode}" == orchestrated ]]; then
    [[ ${#have_fan[@]} -eq 0 ]] || why+=("${branch} still has the fan-out per-gate files (${have_fan[*]}), whose checks Pipelines as Code's App reports, not the platform App the orchestrated ruleset requires. Merge the repository's onboarding resync PR (gates.mode: orchestrated) first")
    [[ ${have_gates} -eq 1 ]] || why+=("${branch} has no .tekton/pull-request-gates.yaml, so nothing posts the checks the orchestrated ruleset requires. Merge the repository's onboarding resync PR (gates.mode: orchestrated) first")
    want="pull-request-gates.yaml:gates-"
  else
    [[ ${have_gates} -eq 0 ]] || why+=("${branch} carries .tekton/pull-request-gates.yaml (the orchestrated file set), whose checks come from the platform App, not the Pipelines as Code App this fan-out ruleset requires. Use --mode orchestrated, or resync the repository back to gates.mode: fanout first")
    want=""
    for gate in $(repo_checks_for "${repo}" | jq -r '.[] | select(.context | endswith("-")) | select(.gate != "image-promotion") | .gate'); do
      want="${want} pull-request-${gate}.yaml:${gate}-"
      grep -qx "pull-request-${gate}.yaml" <<<"${names}" || why+=("${branch} has no .tekton/pull-request-${gate}.yaml, so the required check '${gate}-' would never report and would block every pull request. Run the repository's onboarding resync and merge it first")
    done
  fi
  for n in ${want}; do
    f="${n%%:*}"; gen="${n#*:}"
    grep -qx "${f}" <<<"${names}" || continue
    size="$(jq -r --arg f "${f}" '.tree[] | select(.path == $f) | .size // empty' <<<"${tree}")"
    if ! gh api -H "Accept: application/vnd.github.raw+json" "repos/${repo}/contents/.tekton/${f}?ref=${branch}" >"${tmpd}/file" 2>"${tmpd}/err"; then
      why+=("cannot read .tekton/${f} on ${branch}: $(tr '\n' ' ' <"${tmpd}/err")"); continue; fi
    got="$(wc -c <"${tmpd}/file" | tr -d ' ')"
    if [[ ! "${size}" =~ ^[0-9]+$ || "${got}" != "${size}" || "${got}" -eq 0 ]]; then
      why+=(".tekton/${f} came back as ${got} bytes where the listing says '${size}': a short or unverifiable read is treated as unreadable"); continue; fi
    if ! trig="$(yq -r ".metadata.annotations[\"${trigger_key}\"] // \"\"" "${tmpd}/file" 2>/dev/null)" || ! gen_got="$(yq -r '.metadata.generateName // ""' "${tmpd}/file" 2>/dev/null)"; then
      why+=(".tekton/${f} is not readable YAML"); continue; fi
    [[ "${gen_got}" == "${gen}" ]] || why+=(".tekton/${f} has generateName '${gen_got}', so its check would not be named '${gen}': it is not the platform's file. Run the onboarding resync")
    [[ "${trig}" == "${current_trigger}" ]] || why+=(".tekton/${f} has the trigger '${trig}', not the current one '${current_trigger}' (CG-8): on a pull request it may not start, and a required check that never reports blocks the merge. Run the onboarding resync and merge it first")
  done
  [[ ${#why[@]} -eq 0 ]] && return 0
  echo "${repo}: refused: the ${mode} ruleset would require checks that ${repo}'s ${branch} cannot report." >&2
  for n in "${why[@]}"; do echo "  - ${n}" >&2; done
  echo "  Nothing was applied to any repository. Fix the above, then run again." >&2
  return 1
}
guard_failed=0
for repo in "${repos[@]}"; do guard_repo "${repo}" || guard_failed=1; done
[[ ${guard_failed} -eq 0 ]] || exit 3

for repo in "${repos[@]}"; do
  body="$(body_for "${repo}")"
  if [[ ${dry} -eq 1 ]]; then echo "# ${repo}"; echo "${body}" | jq .; continue; fi
  id="$(gh api "repos/${repo}/rulesets" --jq '.[]|select(.name=="Glidepath Guardrail Checks")|.id' 2>/dev/null || true)"
  if [[ -n "${id}" ]]; then gh api -X PUT "repos/${repo}/rulesets/${id}" --input - <<<"${body}" >/dev/null && echo "updated ${repo} (#${id})"
  else gh api -X POST "repos/${repo}/rulesets" --input - <<<"${body}" >/dev/null && echo "created ${repo}"; fi
done
