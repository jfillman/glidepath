#!/usr/bin/env bash
# W-25, step 1b: the clearance gate's fetch step plans two chart pins per environment (glidepath#322).
#   1. the planning loop (cut from the rendered fetch Task, no network: a chart fetch is recorded) against facts the broker would answer:
#      the head's chart is the Application's pin (identity.yaml over the cluster's defaultChart), else cicd.yaml's; the base's is the same pin,
#      else the base's cicd.yaml; environments that share a pin share one fetch; each side's injection follows the cluster's current default
#   2. chartParity: cicd.yaml against the pin (a warning, Git only), and pin_source per side in the render inputs
#   3. end to end with real helm: the head chart adds an object the base chart does not have, so it is a `added` object in the change request
#      (on main both trees came from one chart and the object was in neither diff)
# Needs helm, yq (mikefarah), jq and python3 + pyyaml. Usage: charts/glidepath-catalog/tests/clearance_gate_pin_test.sh
set -u
here="$(cd "$(dirname "$0")" && pwd)"
cd "$here/../../.."
fx="$(pwd)/charts/glidepath-catalog/tests/fixtures/policy-validation"
fail=0
d="$(mktemp -d)"
trap '[[ -n "${KEEP:-}" ]] || rm -rf "$d"' EXIT
PROTECTION_LIB="$(cat charts/glidepath-catalog/files/lib/protection.sh)"; export PROTECTION_LIB
expect() { # <name> <got> <want>
  if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fail=1; fi
}
helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml \
  --show-only templates/tasks/clearance-gate-fetch.yaml --show-only templates/tasks/clearance-gate.yaml > "$d/task.yaml" || { echo "FAIL: render"; exit 1; }
helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml \
  --show-only templates/tasks/render-manifests.yaml > "$d/rtask.yaml" || { echo "FAIL: render (render-manifests)"; exit 1; }
yq '.spec.steps[] | select(.name == "fetch") | .script' "$d/task.yaml" > "$d/fetch.sh"
{ awk '/^mkdir -p \/work\/charts \/work\/chart-resolved \/work\/observability$/,/^done < \/work\/envs.txt$/' "$d/fetch.sh"
  awk '/# What each protected environment.s destination cluster/ {p=1} /# Who proposed it/ {p=0} p {print}' "$d/fetch.sh"; } > "$d/loop.sh"
awk '/^# BEGIN input-guards$/,/^# END input-guards$/' "$d/fetch.sh" > "$d/guards.sh"
[[ -s "$d/loop.sh" && -s "$d/guards.sh" ]] || { echo "FAIL: the planning loop was not found in the fetch step"; exit 1; }

REPO=https://github.com/acme/airframe; CP=charts/airframe-application; BAKED=v0.3.173; CURRENT=v0.3.180
# plan <scenario> <head cicd.yaml> <base cicd.yaml or -> <facts JSON or -> <env>...: the facts are the broker's answer for the one cluster
plan() {
  local W="$d/$1" cicd="$2" base="$3" facts="$4"; shift 4
  rm -rf "${W}"; mkdir -p "${W}/policies" "${W}/observability" "${W}/repo" "${W}/base"
  : > "${W}/policies/unreadable"; : > "${W}/plan.txt"; : > "${W}/declared.txt"; : > "${W}/fetched"; : > "${W}/observability/dev-values.yaml"
  [[ -z "${ADD_HEAD_CICD:-}" ]] || printf '%s\n' "${cicd}" > "${W}/repo/cicd.yaml"
  [[ "${base}" == - ]] || printf '%s\n' "${base}" > "${W}/base/cicd.yaml"
  [[ "${facts}" == - ]] || printf '%s\n' "${facts}" > "${W}/policies/hangar-prod.facts.json"
  printf 'hangar-prod|%s\n' "$@" > "${W}/envs.txt"
  sed "s#/work#${W}#g" "$d/loop.sh" > "${W}/loop.sh"
  ( cd "${W}" && cicd="${cicd}" CLEARANCE_URL=http://clearance APP_NAME=app dev_cluster="" runtime="" FETCHED="${W}/fetched" \
      DEFAULT_CHART_REPO_URL=${REPO} DEFAULT_CHART_PATH=${CATALOG_PATH:-${CP}} DEFAULT_CHART_REVISION=${BAKED} \
      bash -c 'set -euo pipefail; eval "${PROTECTION_LIB}"; source "$2"; release_base() { REL_WHY="no record"; return 1; }; envs_json="$(echo "${cicd}" | yq -o json ".deploy.environments // []")"
        valid_chart_source() { return 0; }; fetch_repo() { mkdir -p "$3"; echo "$1@$2" >> "${FETCHED}"; echo "$2" > "$3/.rev"; }
        fetched_commit() { printf "%040x" "$(( 16#$(printf %s "$(cat "$1/.rev")" | cksum | cut -d" " -f1 | xargs printf %x) ))"; }
        resolve_rev() { echo "$2" >> "${FETCHED}.resolved"; if [[ -n "${NO_RESOLVE:-}" ]]; then return 0; fi; printf "%040x" "$(( 16#$(printf %s "$2" | cksum | cut -d" " -f1 | xargs printf %x) ))"; }
        source "$1"' _ "${W}/loop.sh" "$d/guards.sh" ) > "${W}/plan.log" 2>&1
  local rc=$?; echo "${rc}" > "${W}/rc"
  [[ ${rc} == 0 || -n "${EXPECT_FAIL:-}" ]] || { echo "FAIL $1: the loop failed: $(cat "${W}/plan.log")"; fail=1; }
}
facts() { # <defaultChart revision or -> <prod chart override JSON or {}>
  jq -nc --arg v "$1" --argjson o "$2" '{clusterDefaults: true, observability: {}, identity: {runtimes: {prod: "java", qa: "java"}, charts: {prod: $o, qa: $o}}}
    + (if $v == "-" then {} else {defaultChart: {repoURL: "'${REPO}'", path: "'${CP}'", targetRevision: $v}} end)'
}
col() { cut -d'|' -f"$2" "$d/$1/plan.txt" | sed "s#$d/$1/charts/#own:#g" | paste -sd ' ' -; }
ins() { jq -c '[.inject.head, .inject.base]' "$d/$1/chart-resolved/hangar-prod__$2.json"; }

# 1. no facts for the cluster: cicd.yaml is the source on both sides, as before
plan nofacts 'deploy: {}' - - prod
expect "no pin: the plan is the default chart on both sides, five columns" "$(cat "$d/nofacts/plan.txt")" "hangar-prod|prod|default|true|default"
expect "no pin: the head's chart comes from cicd.yaml" "$(jq -r .headSource "$d/nofacts/chart-resolved/hangar-prod__prod.json")" cicd.yaml
expect "no pin: nothing is fetched" "$(wc -c < "$d/nofacts/fetched" | tr -d ' ')" 0
expect "no pin: the baked chart is the cluster default, so both sides are injected" "$(ins nofacts prod)" "[true,true]"

# 2. the cluster's default moved on (identity.yaml and cicd.yaml name none): the head renders the Application's pin, not the baked chart
plan pin 'deploy: {}' - "$(facts ${CURRENT} '{}')" prod
expect "pin: head and base are the pin, fetched once" "$(col pin 3,5)" "own:1/${CP}|own:1/${CP}"
expect "pin: one fetch" "$(cat "$d/pin/fetched")" "${REPO}@${CURRENT}"
expect "pin: the source is identity.yaml on both sides" "$(jq -c '[.headSource, .baseSource]' "$d/pin/chart-resolved/hangar-prod__prod.json")" '["identity.yaml","identity.yaml"]'
expect "pin: the pin is the cluster's current default, so both sides are injected" "$(ins pin prod)" "[true,true]"
grep -q '^echo 2 > /work/plan.version$' "$d/fetch.sh" && echo "ok   the fetch step writes plan.version 2" || { echo "FAIL the fetch step does not write plan.version 2"; fail=1; }
expect "pin: chartParity differs (cicd.yaml names the baked chart)" "$(jq -r .chartParity "$d/pin/observability/hangar-prod__prod.inputs.json")" differs
expect "pin: pin_source is git on each side" "$(jq -c .pinSource "$d/pin/observability/hangar-prod__prod.inputs.json")" '{"head":"git","base":"git"}'

# 2b. a defaultChart with a repository and revision but no path: the default path, as the ApplicationSet's helper gives it
plan nopath 'deploy: {}' - "$(jq -nc '{clusterDefaults: true, observability: {}, defaultChart: {repoURL: "'${REPO}'", targetRevision: "'${CURRENT}'"}, identity: {runtimes: {prod: "java"}, charts: {}}}')" prod
expect "no path in defaultChart: the pin is fetched at its revision with the default path" "$(cat "$d/nopath/fetched") $(col nopath 3)" "${REPO}@${CURRENT} own:1/${CP}"
expect "no path in defaultChart: it is the cluster's default, so injected" "$(ins nopath prod)" "[true,true]"

# 2c. the catalog's own defaultChart.path is not the app chart's default: a pin without a path still gets charts/airframe-application
CATALOG_PATH=charts/other plan nopath2 'deploy: {}' - "$(jq -nc '{clusterDefaults: true, observability: {}, defaultChart: {repoURL: "'${REPO}'", targetRevision: "'${CURRENT}'"}, identity: {runtimes: {prod: "java"}, charts: {}}}')" prod
expect "catalog path differs: the pin's path is the app chart's default" "$(col nopath2 3)" "own:1/charts/airframe-application"
expect "catalog path differs: and it is the cluster's current default, so injected" "$(ins nopath2 prod)" "[true,true]"

# 2d. a pin with no targetRevision: the Application uses an install default the gate cannot see, so the gate refuses it, never fetching main
EXPECT_FAIL=1 plan norev 'deploy: {}' - "$(jq -nc '{clusterDefaults: true, observability: {}, defaultChart: {repoURL: "'${REPO}'", path: "'${CP}'"}, identity: {runtimes: {prod: "java"}, charts: {}}}')" prod
expect "no targetRevision: the loop fails, naming the revision" "$(cat "$d/norev/rc") $(grep -c 'names no targetRevision' "$d/norev/plan.log")" "1 1"
expect "no targetRevision: nothing is fetched and nothing planned" "$(wc -c < "$d/norev/fetched" | tr -d ' ')/$(wc -c < "$d/norev/plan.txt" | tr -d ' ')" "0/0"

# 2e. W-25 PR 2: the head side's inputs, as the release record will keep them: the chart with the commit it resolved to, and the injected values
ri() { jq -r "$2" "$d/$1/observability/hangar-prod__prod.inputs.json"; }
commit_of() { printf "%040x" "$(( 16#$(printf %s "$1" | cksum | cut -d" " -f1 | xargs printf %x) ))"; }
expect "inputs: a fetched chart records the commit the checkout is at" "$(ri pin '.releaseInputs.chart | [.repoURL, .path, .targetRevision, .resolvedCommit] | join(" ")')" "${REPO} ${CP} ${CURRENT} $(commit_of ${CURRENT})"
expect "inputs: the head is the cluster default, so it records the pattern and the block it was injected with" "$(ri pin '.releaseInputs | [.serviceNamespacePattern, (.observability | tojson)] | join(" ")')" '{type}-{app}-{env} {"namespace":"","instrumentation":"","runtime":"java"}'
plan inputsobs 'deploy: {}' - "$(jq -nc '{clusterDefaults: true, observability: {namespace: "obs", instrumentation: "obs/auto"}, defaultChart: {repoURL: "'${REPO}'", path: "'${CP}'", targetRevision: "'${CURRENT}'"}, identity: {runtimes: {prod: "java"}, charts: {}}}')" prod
expect "inputs: the observability block is the one the render injects (all three keys)" "$(jq -c '.releaseInputs.observability' "$d/inputsobs/observability/hangar-prod__prod.inputs.json")" '{"namespace":"obs","instrumentation":"obs/auto","runtime":"java"}'
expect "inputs: the time the fetch read the PR is recorded (an RFC 3339 time, or empty when the step did not set it)" "$(jq -r '.releaseInputs | has("at")' "$d/inputsobs/observability/hangar-prod__prod.inputs.json")" true
# the baked default chart is not fetched: its commit is resolved (once for the run), and a chart that cannot be resolved records none
plan baked 'deploy: {}' - "$(facts ${BAKED} '{}')" prod qa
expect "inputs: the baked chart's tag is resolved, once for two environments" "$(cat "$d/baked/fetched.resolved" | paste -sd' ' -)" "${BAKED}"
expect "inputs: ... and the record names that commit" "$(jq -r '.releaseInputs.chart.resolvedCommit' "$d/baked/observability/hangar-prod__prod.inputs.json")" "$(commit_of ${BAKED})"
NO_RESOLVE=1 plan unres 'deploy: {}' - "$(facts ${BAKED} '{}')" prod
expect "inputs: a baked chart whose tag cannot be resolved records no commit, and the plan goes on" "$(jq -c '.releaseInputs.chart | has("resolvedCommit")' "$d/unres/observability/hangar-prod__prod.inputs.json") $(cat "$d/unres/rc")" "false 0"
# an environment's own pin is another chart than the cluster default: no pattern, no block (it was not injected)
plan ownin 'deploy: {}' - "$(facts ${CURRENT} '{"targetRevision":"v0.3.1"}')" prod
expect "inputs: a chart that was not injected records neither the pattern nor the block" "$(ri ownin '.releaseInputs | [has("serviceNamespacePattern"), has("observability")] | join(" ")')" "false false"
expect "inputs: ... and its own commit" "$(ri ownin '.releaseInputs.chart.resolvedCommit')" "$(commit_of v0.3.1)"

# 3. cicd.yaml agrees with the pin: parity matches
plan agree "deploy: {chart: {targetRevision: ${CURRENT}}}" - "$(facts ${CURRENT} '{}')" prod
expect "agree: chartParity matches" "$(jq -r .chartParity "$d/agree/observability/hangar-prod__prod.inputs.json")" match

# 4. two environments on one pin share one fetch and one directory
plan share 'deploy: {}' - "$(facts ${CURRENT} '{}')" prod qa
expect "share: both environments plan the same directory" "$(col share 3 | tr ' ' '\n' | sort -u | wc -l | tr -d ' ')" 1
expect "share: one fetch" "$(wc -l < "$d/share/fetched" | tr -d ' ')" 1

# 5. an environment's own pin (identity.yaml charts) is another chart than the cluster default: fetched, not injected
plan own 'deploy: {}' - "$(facts ${CURRENT} '{"targetRevision":"v0.3.1"}')" prod
expect "own pin: fetched at its revision" "$(cat "$d/own/fetched")" "${REPO}@v0.3.1"
expect "own pin: not the cluster's current default, so not injected" "$(ins own prod)" "[false,false]"

# 6. the PR changes the chart in cicd.yaml (no pin): head and base differ, each fetched once, and the base's is in the plan's fifth column
plan twopin "deploy: {chart: {targetRevision: v0.3.2}}" "deploy: {chart: {targetRevision: v0.3.1}}" - prod qa
expect "two pins: head and base are different directories" "$(col twopin 3,5 | head -1 | awk -F'|' '$1 != $2 {print "differ"}')" differ
expect "two pins: one fetch per distinct chart" "$(paste -sd ' ' "$d/twopin/fetched")" "${REPO}@v0.3.2 ${REPO}@v0.3.1"
expect "two pins: the base's cicd.yaml is the base's source" "$(jq -r .baseSource "$d/twopin/chart-resolved/hangar-prod__prod.json")" cicd.yaml
# a PR that adds cicd.yaml has no base chart of its own: the default chart
plan newcicd "deploy: {chart: {targetRevision: v0.3.2}}" - - prod
expect "no cicd.yaml in the repository (an app repository's is read): both sides" "$(col newcicd 3,5)" "own:1/${CP}|own:1/${CP}"
ADD_HEAD_CICD=1 plan addcicd "deploy: {chart: {targetRevision: v0.3.2}}" - - prod
expect "a PR that adds cicd.yaml: the base has none, so the default chart" "$(col addcicd 3,5)" "own:1/${CP}|default"

# 7. the lookup fails closed on the base too
EXPECT_FAIL=1 plan badbase 'deploy: {}' 'deploy: {chart: [x]}' - prod
expect "an unreadable base cicd.yaml fails the loop, naming the chart lookup" "$(cat "$d/badbase/rc") $(grep -c 'chart lookup' "$d/badbase/plan.log")" "1 1"
[[ ! -s "$d/badbase/plan.txt" ]] && echo "ok   ... and plans nothing" || { echo "FAIL a failed base lookup still planned"; fail=1; }

# 7b. two chart specs whose delimiter-joined forms are equal are two sources: the key is unambiguous
plan collide $'deploy:\n  environments:\n    - name: prod\n      chart: {path: "p", chart: "c|d"}\n    - name: qa\n      chart: {path: "p|c", chart: "d"}' - - prod qa
expect "colliding coordinates are not one cache entry" "$(wc -l < "$d/collide/fetched" | tr -d ' ')" 2

# 8. the render task: each side with its own chart; the object only the head's chart has is added
mkdir -p "$d/bin"; source "${here}/lib/gate_chain.sh"
W="$d/e2e"; P="$W/pub"
mkdir -p "$P/repo/hangar-prod/prod" "$P/base/hangar-prod/prod" "$P/observability" "$P/policies" "$P/charts"
cp -R "$fx/chart" "$P/charts/old"; cp -R "$fx/chart" "$P/charts/new"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: only-in-the-newer-chart\n  namespace: {{ .Release.Namespace }}\ndata: {a: b}\n' > "$P/charts/new/templates/extra.yaml"
: > "$P/observability/hangar-prod.yaml"; : > "$P/policies/unreadable"
cp "$fx/gitops/hangar-prod/prod/release.yaml" "$P/repo/hangar-prod/prod/"; cp "$fx/gitops/hangar-prod/prod/release.yaml" "$P/base/hangar-prod/prod/"
printf 'replicas: 1\n' > "$P/repo/hangar-prod/prod/values.yaml"; cp "$P/repo/hangar-prod/prod/values.yaml" "$P/base/hangar-prod/prod/"
jq -n '{owner: "acme", repo: "gitops-x", pr: 9, head: ("a" * 40), base: ("b" * 40), author: "dana",
  files: [{filename: "hangar-prod/prod/release.yaml", status: "modified", additions: 1, deletions: 1}], looksAgent: false,
  provenance: null, checkRuns: [], checksWait: {outcome: "complete"}, policyCommit: ""}' > "$P/meta.json"
echo "hangar-prod|prod|${W}/vol/inputs/charts/new|true|${W}/vol/inputs/charts/old" > "$P/plan.txt"; echo hangar-prod\|prod\|missing > "$P/declared.txt"; echo 2 > "$P/plan.version"
gate_chain "$d/task.yaml" "$d/rtask.yaml" clearance-gate "$W" app
expect "e2e: render and ingest succeed" "$(cat "$W/render.rc")$(cat "$W/ingest.rc")" 00
c="$W/eval/hangar-prod__prod/change.json"
expect "e2e: the object only the newer chart adds is added" "$(jq -r '[.objects[] | select(.kind == "ConfigMap") | .op] | join(",")' "$c" 2>/dev/null)" added
expect "e2e: the objects both charts render are unchanged" "$(jq -r '[.objects[] | select(.kind != "ConfigMap") | .op] | unique | join(",")' "$c" 2>/dev/null)" unchanged
# the per-side injection file: head is the cluster's default chart (the baked `default` here), base is not
printf 'observability: {"namespace": "o", "instrumentation": "o/a", "runtime": "java"}\n' > "$P/observability/hangar-prod__prod.yaml"
echo "hangar-prod|prod|default|true|${W}/vol/inputs/charts/old" > "$P/plan.txt"; echo 2 > "$P/plan.version"
printf 'head=true\nbase=false\n' > "$P/observability/hangar-prod__prod.inject"
gate_chain "$d/task.yaml" "$d/rtask.yaml" clearance-gate "$W" app
expect "inject head=true base=false: render and ingest succeed" "$(cat "$W/render.rc")$(cat "$W/ingest.rc")" 00
expect "inject head=true: the head gets the namespace pattern and observability" "$(grep -cE '^(serviceNamespacePattern|observability):' "$W/rtmp/scratch/injected.hangar-prod.prod.yaml")" 2
expect "inject base=false: the base gets neither" "$(grep -cE '^(serviceNamespacePattern|observability):' "$W/rtmp/scratch/injected.hangar-prod.prod.base.yaml")" 0
# false for the literal default chart clears the old rule (chart == default) for that side
printf 'head=false\nbase=false\n' > "$P/observability/hangar-prod__prod.inject"
gate_chain "$d/task.yaml" "$d/rtask.yaml" clearance-gate "$W" app
expect "inject head=false on the baked chart: nothing is injected into the head" "$(grep -cE '^(serviceNamespacePattern|observability):' "$W/rtmp/scratch/injected.hangar-prod.prod.yaml")" 0
# without the file the baked `default` chart decides, as in step 1a
rm "$P/observability/hangar-prod__prod.inject"
gate_chain "$d/task.yaml" "$d/rtask.yaml" clearance-gate "$W" app
expect "no inject file: the baked chart is injected, the other side is not" "$(grep -cE '^(serviceNamespacePattern|observability):' "$W/rtmp/scratch/injected.hangar-prod.prod.yaml")/$(grep -cE '^(serviceNamespacePattern|observability):' "$W/rtmp/scratch/injected.hangar-prod.prod.base.yaml")" "2/0"
echo "hangar-prod|prod|${W}/vol/inputs/charts/new|true|${W}/vol/inputs/charts/old" > "$P/plan.txt"
# the same plan with one chart for both sides (a four-column plan, version 1) puts the object in neither diff
echo "hangar-prod|prod|${W}/vol/inputs/charts/new|true" > "$P/plan.txt"; echo 1 > "$P/plan.version"
gate_chain "$d/task.yaml" "$d/rtask.yaml" clearance-gate "$W" app
expect "e2e: with one chart for both sides the object is in both trees (unchanged)" "$(jq -r '[.objects[] | select(.kind == "ConfigMap") | .op] | join(",")' "$c" 2>/dev/null)" unchanged

[[ "${fail}" == 0 ]] && echo "PASS clearance_gate_pin_test" || { echo "FAILED (KEEP=1 keeps ${d})"; exit 1; }
