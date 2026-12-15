#!/usr/bin/env bash
# detect-bypass-merge.yaml's check step, as rendered, against a fake curl (GitHub) - the break-glass detector's view of
# a merged gitops PR. 2026-10-28: with releaseGuardrailOverridesByApp a gate advisory for one app (backstage:
# image-scan) is not a bypass when that app's PR merges past it red, and still is for every other app; a red gate
# that is not advisory for the app is still reported, and a non-gitops repo gets no per-app exemption.
# Needs helm, yq (mikefarah v4) and jq.
# Usage: charts/glidepath-catalog/tests/detect_bypass_merge_test.sh
set -u
cd "$(dirname "$0")/../../.."
fail=0
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
SHA=1111111111111111111111111111111111111111

render() { # <out> [extra helm args...]
  local out="$1"; shift
  helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml "$@" \
    --show-only templates/tasks/detect-bypass-merge.yaml | yq '.spec.steps[] | select(.name == "check") | .script' \
    | sed "s#/var/run/secrets/slack#$work/slack#" > "$work/$out"
  [[ -s "$work/$out" ]] || { echo "FAIL: no check step rendered ($out)"; exit 1; }
}
render step.sh --set-json 'releaseGuardrailOverridesByApp={"backstage":{"image-scan":{"required":false}}}'
render step-default.sh
# C-7: Clearance's App reports the agent checks (agentGates.clearanceChecks with a clearanceUrl).
render step-clearance.sh --set agentGates.clearanceUrl=http://clearance.example --set agentGates.clearanceChecks=true
# clearanceChecks without a clearanceUrl is the fallback: no Clearance on the cluster, agent-gates- stays.
render step-nourl.sh --set agentGates.clearanceChecks=true

# CG-4: the env that carries the matrix, its jq and glidepath-api's URL (not script text), one file each.
helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml --show-only templates/tasks/detect-bypass-merge.yaml > "$work/task.yaml" || exit 1
for n in GUARDRAIL_MATRIX APPLICABILITY_JQ CLASSIFICATION_API_URL; do
  yq -r ".spec.steps[] | select(.name == \"check\") | .env[] | select(.name == \"$n\") | .value" "$work/task.yaml" > "$work/env-$n"
  [[ -s "$work/env-$n" ]] || { echo "FAIL: the check step has no $n"; exit 1; }
done
echo na-tok > "$work/na-token"

mkdir -p "$work/bin" "$work/lib"
echo 'github_app_installation_token() { echo gh-token; }' > "$work/lib/github-app.sh"
cat > "$work/bin/curl" <<'EOF'
#!/usr/bin/env bash
url="" out="" prev=""
for a in "$@"; do [[ "$a" == http* ]] && url="$a"; [[ "$prev" == -o ]] && out="$a"; prev="$a"; done
case "$url" in
  */classification*)   # glidepath-api's stored classification of the merged head (cls.json): the body to -o, the code to stdout
    [[ ! -f "$FX/cls-down" ]] || exit 7
    if [[ -f "$FX/cls.json" ]]; then cat "$FX/cls.json" > "$out"; printf 200; else echo '{}' > "$out"; printf 404; fi ;;
  */pulls/9) cat "$FX/pr.json" ;;
  */check-runs*) cat "$FX/checks.json" ;;
  *) echo "unexpected $url" >&2; exit 22 ;;
esac
EOF
chmod +x "$work/bin/"*

expect() { # <name> <got> <want>
  if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fail=1; fi
}
scenario() { # <name> <red gate,...>: a merged PR whose head has every registry gate green except the listed ones
  FX="$work/fx-$1"; mkdir -p "$FX"; export FX
  jq -n --arg sha "$SHA" '{head: {sha: $sha}, merged_by: {login: "riley"}, title: "Release", html_url: "https://github.com/x/pull/9"}' > "$FX/pr.json"
  jq -n --arg red ",$2," '{check_runs: [ "sast","image-scan","provenance","sbom","values","itsm","policy-validation","agent-gates","qa","api-compat"
          | . as $g | {name: ("Pipelines as Code CI / " + $g + "-"), status: "completed",
             conclusion: (if ($red | contains("," + $g + ",")) then "failure" else "success" end)} ]}' > "$FX/checks.json"
}
run() { # <repo> [step]
  ( cd "$FX" && PATH="$work/bin:$PATH" PLATFORM_LIB="$work/lib" GITHUB_TOKEN_BROKER_URL=x \
      GUARDRAIL_MATRIX="$(cat "$work/env-GUARDRAIL_MATRIX")" APPLICABILITY_JQ="$(cat "$work/env-APPLICABILITY_JQ")" \
      CLASSIFICATION_API_URL="$(cat "$work/env-CLASSIFICATION_API_URL")" NA_TOKEN_PATH="$work/na-token" \
      REPO_URL="https://github.com/jfillman/$1" PR_NUMBER=9 MERGED=true bash "$work/${2:-step.sh}" ) > "$FX/out" 2>&1
  echo $? > "$FX/rc"
}
bypass() { grep -o 'BYPASS DETECTED.*' "$FX/out" | sed 's/.*despite: //'; }

# Checks under the current PaC application name (catalog pipelinesAsCode.applicationName) read the same as the legacy one.
scenario renamed ""; jq '.check_runs |= map(.name |= sub("^Pipelines as Code CI"; "Glidepath"))' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run gitops-gate-api
expect "renamed checks, all green: no bypass" "$(bypass)" ""
scenario renamed-red sast; jq '.check_runs |= map(.name |= sub("^Pipelines as Code CI"; "Glidepath"))' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run gitops-gate-api
expect "renamed checks, sast red: bypass" "$(bypass)" "sast (failure)"

scenario backstage-scan image-scan; run gitops-backstage
expect "backstage, image-scan red: exit 0" "$(cat "$FX/rc")" 0
expect "backstage, image-scan red: no bypass" "$(bypass)" ""
expect "backstage, image-scan red: normal merge" "$(grep -c 'normal merge, no bypass detected' "$FX/out")" 1

scenario other-scan image-scan; run gitops-gate-api
expect "gate-api, image-scan red: bypass" "$(bypass)" "image-scan (failure)"

scenario backstage-sbom image-scan,sbom; run gitops-backstage
expect "backstage, image-scan + sbom red: sbom only" "$(bypass)" "sbom (failure)"

scenario not-gitops image-scan; run backstage
expect "repo backstage (not gitops-backstage): bypass" "$(bypass)" "image-scan (failure)"

scenario default-render image-scan; run gitops-backstage step-default.sh
expect "chart default, backstage, image-scan red: bypass" "$(bypass)" "image-scan (failure)"

# ---- C-7: the agent gate is Clearance's two check runs, named exactly and posted by another App
clearance_scenario() { # <name> <red gate,...>: PaC gates under "Glidepath / <g>-", Clearance's under its exact names
  scenario "$1" "$2"
  jq --arg red ",$2," '.check_runs |= (map(select(.name | test("agent-gates") | not) | .name |= sub("^Pipelines as Code CI"; "Glidepath"))
      + ["agent-identity","agent-scope"] | map(if type == "string" then {name: ("Clearance / " + .), status: "completed", conclusion: "success"} else . end))
      | .check_runs |= map(if (.name | sub("^Clearance / "; "")) as $g | ($red | contains("," + $g + ",")) then .conclusion = "failure" else . end)' \
    "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
}
clearance_scenario cc-green ""; run gitops-gate-api step-clearance.sh
expect "clearance: all green, no bypass" "$(bypass)" ""
expect "clearance: all green, normal merge" "$(grep -c 'normal merge, no bypass detected' "$FX/out")" 1
clearance_scenario cc-identity agent-identity; run gitops-gate-api step-clearance.sh
expect "clearance: agent-identity red is a bypass" "$(bypass)" "agent-identity (failure)"
clearance_scenario cc-scope agent-scope; run gitops-gate-api step-clearance.sh
expect "clearance: agent-scope red is a bypass" "$(bypass)" "agent-scope (failure)"
clearance_scenario cc-missing ""; jq '.check_runs |= map(select(.name != "Clearance / agent-scope"))' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run gitops-gate-api step-clearance.sh
expect "clearance: no agent-scope check (App not installed) is a bypass" "$(bypass)" "agent-scope (missing)"
# Clearance's `unattested` (a warning, reported neutral) is not a bypass; a Glidepath gate's neutral still is
clearance_scenario cc-neutral ""; jq '.check_runs |= map(if .name == "Clearance / agent-identity" then .conclusion = "neutral" else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run gitops-gate-api step-clearance.sh
expect "clearance: neutral (unattested) is not a bypass" "$(bypass)" ""
# The propose class: agent-scope is neutral, titled "needs a person: ...", until a person merges the PR. Merged by a person it is
# no bypass (Clearance's replacement may not be on the check list yet); merged by a bot or an agents' login it is one.
needs_person_scenario() { # <name> <merger login> <merger type>
  clearance_scenario "$1" ""
  jq '.check_runs |= map(if .name == "Clearance / agent-scope" then .conclusion = "neutral" | .output = {title: "needs a person: cicd.yaml"} else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
  jq --arg l "$2" --arg t "$3" '.merged_by = {login: $l, type: $t}' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"
}
needs_person_scenario np-person riley User; run gitops-gate-api step-clearance.sh
expect "propose: needs-a-person neutral, merged by a person: no bypass" "$(bypass)" ""
needs_person_scenario np-bot "some-app[bot]" Bot; run gitops-gate-api step-clearance.sh
expect "propose: needs-a-person neutral, merged by a bot: bypass" "$(bypass)" "agent-scope (neutral)"
needs_person_scenario np-bot-login "hangar-autopilot-agents[bot]" User; run gitops-gate-api step-clearance.sh
expect "propose: needs-a-person neutral, merged by the agents' login: bypass" "$(bypass)" "agent-scope (neutral)"
needs_person_scenario np-unknown riley User; jq 'del(.merged_by)' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"; run gitops-gate-api step-clearance.sh
expect "propose: needs-a-person neutral, merger unknown: bypass" "$(bypass)" "agent-scope (neutral)"
needs_person_scenario np-other riley User; jq '.check_runs |= map(if .name == "Clearance / agent-identity" then .conclusion = "neutral" | .output = {title: "Warning: unattested"} else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run gitops-gate-api step-clearance.sh
expect "propose: an unattested neutral on another check stays a warning" "$(bypass)" ""
# a check run of another name (a Glidepath-named agent-identity-) is not Clearance's
clearance_scenario cc-impostor ""; jq '.check_runs |= map(if .name == "Clearance / agent-identity" then .name = "Glidepath / agent-identity-" else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run gitops-gate-api step-clearance.sh
expect "clearance: a Glidepath-named agent-identity- does not count" "$(bypass)" "agent-identity (missing)"
# the per-cluster override: advisory is not a bypass concern only through required: false (renders out of the set)
render step-clearance-adv.sh --set agentGates.clearanceUrl=http://clearance.example --set agentGates.clearanceChecks=true \
  --set-json 'releaseGuardrailOverrides={"agent-scope":{"required":false}}'
clearance_scenario cc-adv agent-scope; run gitops-gate-api step-clearance-adv.sh
expect "clearance: agent-scope advisory per cluster, red: no bypass" "$(bypass)" ""
# the fallback: no clearanceUrl keeps Glidepath's agent-gates- check, and never reads Clearance's names
scenario fallback agent-gates; run gitops-gate-api step-nourl.sh
expect "no Clearance: agent-gates- red is a bypass" "$(bypass)" "agent-gates (failure)"

# ---- CG-4: n/a (change-aware release gates, spec section 6.3). A gate that does not apply to the merged head's change kind is
# skipped and listed as n/a; a MISSING check for a gate that applies is still a bypass; with no answer from glidepath-api nothing is
# n/a (fail closed: every required gate counts).
classified() { # kind fileClasses-json [head]: glidepath-api's stored classification of the merged head
  jq -n --arg k "$1" --argjson fc "$2" --arg sha "${3:-$SHA}" '{head: $sha, kind: $k, renderCheck: "none", envs: [{cluster: "hangar-prod", env: "prod", kind: $k, fileClasses: $fc}]}' > "$FX/cls.json"
}
drop() { local r="[]"; for g in "$@"; do r="$(jq -c --arg g "$g" '. + ["Pipelines as Code CI / " + $g + "-"]' <<<"$r")"; done
  jq --argjson r "$r" '.check_runs |= map(select(.name as $n | $r | index($n) | not))' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"; }
NA_CONFIG="sast, image-scan, sbom, values"  # qa and api-compat are advisory by registry: not in the required set
# a merged hand config change: the content gates and values never ran (no check), and nothing was bypassed.
scenario na-config ""; classified config '["manifest"]'; drop sast image-scan sbom values qa api-compat; run gitops-gate-api
expect "n/a: a config change with its n/a checks absent is no bypass" "$(bypass)" ""
expect "n/a: exit 0 and a normal merge" "$(cat "$FX/rc")/$(grep -c 'normal merge, no bypass detected' "$FX/out")" 0/1
expect "n/a: the n/a gates are listed, not passed" "$(grep -o 'n/a for this config change[^:]*: .*' "$FX/out" | sed 's/.*: //')" "$NA_CONFIG"
# the n/a gates' checks are green when the PaC runs posted them (the not-applicable task): still n/a, still no bypass
scenario na-config-green ""; classified config '["manifest"]'; run gitops-gate-api
expect "n/a: green checks of n/a gates are no bypass and still listed n/a" "$(bypass)/$(grep -c "$NA_CONFIG" "$FX/out")" "/1"
# orchestrated mode (gate orchestration GO-3): the plan task posts a completed NEUTRAL "n/a: <kind>" check for a gate the change makes
# n/a (a fanout n/a gate's own run is green). It is satisfied, but only for a gate the stored classification makes n/a, and only with
# that title.
neutralize() { # <title> <gate>...: those gates' checks become completed neutral checks with that title
  local t="$1"; shift
  for g in "$@"; do jq --arg n "Pipelines as Code CI / ${g}-" --arg t "${t}" '.check_runs |= map(if .name == $n then .conclusion = "neutral" | .output = {title: $t} else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"; done
}
scenario na-neutral ""; classified config '["manifest"]'; neutralize "n/a: config" sast image-scan sbom values qa api-compat; run gitops-gate-api
expect "n/a neutral: the n/a gates' neutral n/a checks are no bypass" "$(bypass)/$(grep -c "$NA_CONFIG" "$FX/out")" "/1"
scenario na-neutral-applies ""; classified config '["manifest"]'; neutralize "n/a: config" sast image-scan sbom values qa api-compat provenance; run gitops-gate-api
expect "n/a neutral negative: a neutral n/a of a gate that applies is a bypass" "$(bypass)" "provenance (neutral)"
scenario na-neutral-plain ""; classified config '["manifest"]'; neutralize "something else" sast; run gitops-gate-api
expect "n/a neutral negative: a neutral of an n/a gate with another title is a bypass" "$(bypass)" "sast (neutral)"
scenario na-neutral-noclass ""; neutralize "n/a: config" sast; run gitops-gate-api
expect "n/a neutral negative: no classification, a neutral n/a is a bypass" "$(bypass)" "sast (neutral)"
# negative: a gate that applies to a config change (provenance) has no check: still a bypass, and the n/a ones stay skipped.
scenario na-applies-missing ""; classified config '["manifest"]'; drop sast image-scan sbom values qa api-compat provenance; run gitops-gate-api
expect "n/a negative: a MISSING check for a gate that applies is still a bypass" "$(bypass)" "provenance (missing)"
# negative: the same for a gate that applies and failed.
scenario na-applies-red policy-validation; classified config '["manifest"]'; drop sast image-scan sbom values qa api-compat; run gitops-gate-api
expect "n/a negative: a red gate that applies is still a bypass" "$(bypass)" "policy-validation (failure)"
# negative: an n/a gate whose check is red is still red.
scenario na-red sast; classified config '["manifest"]'; run gitops-gate-api
expect "n/a negative: a red check of an n/a gate is not hidden" "$(bypass)" "sast (failure)"
# negative: an n/a gate whose check is still running (no conclusion yet) is not skipped.
scenario na-running ""; classified config '["manifest"]'; drop sast image-scan sbom values qa api-compat
jq '.check_runs += [{name: "Pipelines as Code CI / sast-", status: "in_progress", conclusion: null}]' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"; run gitops-gate-api
expect "n/a negative: a running check of an n/a gate is not skipped" "$(bypass)" "sast (missing)"
# negative: an image release has no n/a gate: a missing check is a bypass.
scenario na-image-release ""; classified image-release '["values"]'; drop sast; run gitops-gate-api
expect "n/a negative: an image release has no n/a gates: missing sast is a bypass" "$(bypass)" "sast (missing)"
# values is judged when a values file changed.
scenario na-values ""; classified config '["values"]'; drop values; run gitops-gate-api
expect "n/a negative: a config change touching a values file judges values: missing is a bypass" "$(bypass)" "values (missing)"
# fail closed: no classification stored for the head (merged past the checks, nothing ever classified it), an unreachable API, a
# classification of another head: nothing is n/a.
scenario na-none ""; drop sast image-scan sbom values qa api-compat; run gitops-gate-api
expect "n/a fail closed: no stored classification: every required gate counts" "$(bypass)" "sast (missing), image-scan (missing), sbom (missing), values (missing)"
scenario na-down ""; classified config '["manifest"]'; touch "$FX/cls-down"; drop sast; run gitops-gate-api
expect "n/a fail closed: glidepath-api unreachable: missing sast is a bypass" "$(bypass)" "sast (missing)"
scenario na-other-head ""; classified config '["manifest"]' 2222222222222222222222222222222222222222; drop sast; run gitops-gate-api
expect "n/a fail closed: another head's classification does not count" "$(bypass)" "sast (missing)"
# a repository that is not gitops-<app>: nothing to ask, nothing n/a
scenario na-not-gitops ""; classified config '["manifest"]'; drop sast; run backstage
expect "n/a: not a gitops repository: missing sast is a bypass" "$(bypass)" "sast (missing)"

[[ "${fail}" == 0 ]] && echo "PASS detect_bypass_merge_test" || exit 1
