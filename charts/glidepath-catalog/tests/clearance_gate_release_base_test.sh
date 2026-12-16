#!/usr/bin/env bash
# W-25 PR 3: the clearance gate's base side comes from the app's own release record.
#   1. the fetch step's planning loop (cut from the rendered Task; no network: kubectl, git and the chart fetch are stubs, the guards are
#      the real ones): the record with the newest `healthyAt` of the same app, cluster and environment, whatever its state, gives the base
#      chart (its recorded commit is what is fetched) and the values injected into the base; a record that never was healthy is ignored
#   2. no record, a record without the new fields, unreadable records, a record that is not of the expected shape, coordinates the chart-source
#      guard refuses, a commit that cannot be fetched: the base is Git (B2), the gate does not fail, and the reason is kept for the summary
#   3. the render task with real helm: the base renders with the older chart and the head with the new one, so an object the new chart adds is
#      `added` in the diff; the base gets exactly the recorded observability block and serviceNamespacePattern (each only when present), however
#      hostile their text, and no predicate decides it
#   4. the PR comment says which base each environment was compared with, and why when it was Git
# CATALOG=<a chart directory> runs the same checks against another copy of the catalog (the old code, to see them fail).
# Needs helm, yq (mikefarah), jq and python3 + pyyaml. Usage: charts/glidepath-catalog/tests/clearance_gate_release_base_test.sh
set -u
here="$(cd "$(dirname "$0")" && pwd)"
cd "$here/../../.."
CATALOG="${CATALOG:-charts/glidepath-catalog}"
fx="$(pwd)/charts/glidepath-catalog/tests/fixtures/policy-validation"
fail=0
d="$(mktemp -d)"
trap '[[ -n "${KEEP:-}" ]] || rm -rf "$d"' EXIT
PROTECTION_LIB="$(cat charts/glidepath-catalog/files/lib/protection.sh)"; export PROTECTION_LIB
RELEASE_BASE_LIB="$(cat "${CATALOG}/files/lib/release-base.sh" 2>/dev/null)"; export RELEASE_BASE_LIB
expect() { # <name> <got> <want>
  if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fail=1; fi
}
V=charts/glidepath-catalog/tests/values.example.yaml
helm template t "${CATALOG}" -f "${V}" --show-only templates/tasks/clearance-gate-fetch.yaml --show-only templates/tasks/clearance-gate.yaml > "$d/task.yaml" || { echo "FAIL: render"; exit 1; }
helm template t "${CATALOG}" -f "${V}" --show-only templates/tasks/render-manifests.yaml > "$d/rtask.yaml" || { echo "FAIL: render (render-manifests)"; exit 1; }
yq '.spec.steps[] | select(.name == "fetch") | .script' "$d/task.yaml" > "$d/fetch.sh"
{ awk '/^mkdir -p \/work\/charts \/work\/chart-resolved \/work\/observability$/,/^done < \/work\/envs.txt$/' "$d/fetch.sh"
  awk '/# What each protected environment.s destination cluster/ {p=1} /# Who proposed it/ {p=0} p {print}' "$d/fetch.sh"; } > "$d/loop.sh"
awk '/^# BEGIN input-guards$/,/^# END input-guards$/' "$d/fetch.sh" > "$d/guards.sh"
[[ -s "$d/loop.sh" && -s "$d/guards.sh" ]] || { echo "FAIL: the planning loop was not found in the fetch step"; exit 1; }

REPO=https://github.com/acme/airframe; CP=charts/airframe-application; BAKED=v0.3.173; CURRENT=v0.3.180
C_OLD="$(printf '%040x' 4660)"; C_MID="$(printf '%040x' 9029)"; C_NEW="$(printf '%040x' 13398)"
# stubs of what the loop calls: kubectl answers from $RECORDS (a file), git creates a checkout of the commit asked for
cat > "$d/stubs.sh" <<'STUBS'
kubectl() { echo "$*" >> "${KLOG}"; [[ -z "${KFAIL:-}" ]] || return 1; cat "${RECORDS}"; }
repo_auth() { CLONE_URL="$1.git"; }
git_auth_clear() { :; }
with_retry() { shift 2; "$@"; }  # with_retry <n> -- <command>
git() { # -C <dir> <verb> ...
  local dir="$2" verb="$3"
  case "${verb}" in
    init) mkdir -p "${dir}" ;;
    fetch) [[ -z "${GIT_FAIL:-}" ]] || return 1; echo "${@: -1}" >> "${COMMITS}"; echo "${@: -1}" > "${dir}/.rev"; mkdir -p "${dir}/charts/airframe-application"
           touch "${dir}/Chart.yaml" "${dir}/charts/airframe-application/Chart.yaml" ;;
  esac
}
fetched_commit() { cat "$1/.rev" 2>/dev/null | grep -E '^[0-9a-f]{40}$' || true; }
resolve_rev() { :; }
STUBS
rec() { # <name> <state> <healthyAt> <inputs JSON, or "" for none, or raw:<text>>: one release record
  jq -nc --arg n "$1" --arg s "$2" --arg h "$3" --arg i "$4" '{metadata: {name: $n}, data: ({state: $s, prUrl: "https://github.com/o/gitops-app/pull/1"}
    + (if $h != "" then {healthyAt: $h} else {} end)
    + (if $i == "" then {} elif ($i | startswith("raw:")) then {renderInputs: ($i | ltrimstr("raw:"))} else {renderInputs: $i} end))}'
}
inputs() { # <commit> <tag> [extra]: render inputs as join-release writes them
  local extra='{}'; [[ $# -lt 3 ]] || extra="$3"
  jq -nc --arg c "$1" --arg t "$2" --argjson x "${extra}" '{chart: {repoURL: "'${REPO}'", path: "'${CP}'", targetRevision: $t, resolvedCommit: $c},
    serviceNamespacePattern: "{type}-{app}-{env}", observability: {namespace: "obs", instrumentation: "obs/auto", runtime: "java"}} + $x'
}
facts() { # <default chart revision>
  jq -nc --arg v "$1" '{clusterDefaults: true, observability: {namespace: "obs-now", instrumentation: "obs-now/auto"}, defaultChart: {repoURL: "'${REPO}'", path: "'${CP}'", targetRevision: $v},
    identity: {runtimes: {prod: "java"}, charts: {prod: {}}}}'
}
# plan <scenario> <records JSON items, as a JSON array> [VAR=value ...]: the loop for one environment (prod) on cluster hangar-prod; the head is the
# cluster's current default chart ($CURRENT, fetched), cicd.yaml says nothing
plan() {
  local name="$1" W="$d/$1" items="$2"; shift 2
  rm -rf "${W}"; mkdir -p "${W}/policies" "${W}/observability" "${W}/repo" "${W}/base"
  : > "${W}/policies/unreadable"; : > "${W}/plan.txt"; : > "${W}/declared.txt"; : > "${W}/observability/dev-values.yaml"; : > "${W}/commits"; : > "${W}/klog"
  facts "${CURRENT}" > "${W}/policies/hangar-prod.facts.json"
  jq -nc --argjson i "${items}" '{items: $i}' > "${W}/records.json"
  echo 'hangar-prod|prod' > "${W}/envs.txt"
  sed "s#/work#${W}#g" "$d/loop.sh" > "${W}/loop.sh"
  ( cd "${W}" && env "$@" WDIR="${W}" cicd="deploy: {}" CLEARANCE_URL=http://clearance APP_NAME=app NAMESPACE=app-app-cicd dev_cluster="" runtime="" RECORDS="${W}/records.json" KLOG="${W}/klog" COMMITS="${W}/commits" FETCHED="${W}/fetched" \
      DEFAULT_CHART_REPO_URL=${REPO} DEFAULT_CHART_PATH=${CP} DEFAULT_CHART_REVISION=${BAKED} \
      bash -c 'set -euo pipefail; eval "${PROTECTION_LIB}"; source "$2"; source "$3"; eval "$(sed "s#/work#${WDIR}#g" <<<"${RELEASE_BASE_LIB}")"; envs_json="[]"
        fetch_repo() { mkdir -p "$3"; echo "$1@$2" >> "${FETCHED}"; echo "$2" > "$3/.rev"; }
        source "$1"' _ "${W}/loop.sh" "$d/guards.sh" "$d/stubs.sh" ) > "${W}/plan.log" 2>&1
  echo $? > "${W}/rc"
  [[ "$(cat "${W}/rc")" == 0 ]] || { echo "FAIL ${name}: the loop failed: $(tail -5 "${W}/plan.log")"; fail=1; }
}
res() { jq -r "$2" "$d/$1/chart-resolved/hangar-prod__prod.json"; }
inp() { jq -r "$2" "$d/$1/observability/hangar-prod__prod.inputs.json"; }
basecol() { cut -d'|' -f5 "$d/$1/plan.txt" | sed "s#$d/$1/charts/#own:#"; }
T_OLD=2026-12-01T10:00:00Z; T_MID=2026-12-08T10:00:00Z; T_NEW=2026-12-14T10:00:00Z

# ---- 1. the newest healthy record is the base ----
plan older "[$(rec release-tracking-r1 healthy ${T_OLD} "$(inputs ${C_OLD} v0.3.173)"), $(rec release-tracking-r2 proposed '' "$(inputs ${C_NEW} ${CURRENT})")]"
expect "1. the base chart is the recorded one, the head the cluster's current default" "$(cut -d'|' -f3,5 "$d/older/plan.txt" | sed "s#$d/older/charts/#own:#g")" "own:1/${CP}|own:2/${CP}"
expect "1. the recorded commit is what is fetched (not its tag)" "$(sed 's#.*@##' "$d/older/fetched" | paste -sd' ' -) $(paste -sd' ' - < "$d/older/commits")" "${CURRENT} ${C_OLD}"
expect "1. pin_source is release for the base, git for the head" "$(inp older '.pinSource | [.head, .base] | join(" ")')" "git release"
expect "1. the record is named" "$(inp older '.baseRecord')" release-tracking-r1
expect "1. the base is injected as the record says, not by the predicate (it is not the cluster's default chart)" "$(printf '%s\n' "$(cat "$d/older/observability/hangar-prod__prod.inject")" | paste -sd' ' -)" "head=true base=release"
expect "1. ... the values are exactly the record's" "$(jq -S -c . "$d/older/observability/hangar-prod__prod.base-inject.json")" \
  '{"observability":{"instrumentation":"obs/auto","namespace":"obs","runtime":"java"},"serviceNamespacePattern":"{type}-{app}-{env}"}'
expect "1. the label selector names the app, cluster and environment" "$(grep -c 'hangar.io/app=app,hangar.io/env=prod,hangar.io/cluster=hangar-prod' "$d/older/klog")" 1

# the newest healthyAt, whatever the state; a newer record that never was healthy is ignored
plan newest "[$(rec release-tracking-a healthy ${T_OLD} "$(inputs ${C_OLD} v0.3.1)"), $(rec release-tracking-b healthy ${T_MID} "$(inputs ${C_MID} v0.3.2)"), $(rec release-tracking-c merged '' "$(inputs ${C_NEW} v0.3.3)"), $(rec release-tracking-d proposed '' "$(inputs ${C_NEW} v0.3.4)"), $(rec release-tracking-e superseded ${T_NEW} "$(inputs ${C_NEW} v0.3.5)")]"
expect "1. the record with the newest healthyAt is the base, superseded or not; proposed and merged ones are not" "$(inp newest '.baseRecord')" "release-tracking-e"
expect "1. ... and what is fetched is its commit" "$(tail -1 "$d/newest/commits")" "${C_NEW}"
# a newer release that failed has already superseded the running one: the running one is still the base
for s in aborted degraded sync-failed; do
  plan failed "[$(rec release-tracking-r1 superseded ${T_OLD} "$(inputs ${C_OLD} v0.3.173)"), $(rec release-tracking-r2 ${s} '' "$(inputs ${C_NEW} ${CURRENT})")]"
  expect "1. after a release that ended ${s}, the last healthy one is the base" "$(inp failed '[.pinSource.base, .baseRecord] | join(" ")') $(tail -1 "$d/failed/commits")" "release release-tracking-r1 ${C_OLD}"
done
# a rollback is a release of its own, with a later healthyAt (listed first here: the order of the records does not matter)
plan rollback "[$(rec release-tracking-r2 healthy ${T_NEW} "$(inputs ${C_OLD} v0.3.173)"), $(rec release-tracking-r1 rolled-back ${T_MID} "$(inputs ${C_MID} v0.3.2)")]"
expect "1. after a rollback, the rollback is the base" "$(inp rollback '.baseRecord') $(tail -1 "$d/rollback/commits")" "release-tracking-r2 ${C_OLD}"
# the recorded commit of the same tag as the head's: its own checkout, fetched once
plan same "[$(rec release-tracking-r1 healthy ${T_OLD} "$(inputs ${C_OLD} ${CURRENT})")]"
expect "1. the recorded commit is fetched once" "$(wc -l < "$d/same/commits" | tr -d ' ')" 1
# only the keys the record has are injected
plan partial "[$(rec release-tracking-r1 healthy ${T_OLD} "$(inputs ${C_OLD} v0.3.173 | jq -c 'del(.serviceNamespacePattern)')")]"
expect "1. a record with no serviceNamespacePattern: none in the base's values" "$(jq -c 'keys' "$d/partial/observability/hangar-prod__prod.base-inject.json")" '["observability"]'
plan bare "[$(rec release-tracking-r1 healthy ${T_OLD} "$(inputs ${C_OLD} v0.3.173 | jq -c '{chart}')")]"
expect "1. a record with neither: the base gets neither, and it is still the release's" "$(cat "$d/bare/observability/hangar-prod__prod.base-inject.json") $(inp bare '.pinSource.base')" "{} release"

# ---- 2. falling back to Git ----
git_why() { # <scenario> <expected text in the reason>
  expect "2. $1: the base is Git, the gate goes on" "$(inp "$1" '.pinSource.base') rc=$(cat "$d/$1/rc") $(cut -d'|' -f3,5 "$d/$1/plan.txt" | sed "s#$d/$1/charts/#own:#g")" "git rc=0 own:1/${CP}|own:1/${CP}"
  expect "2. $1: the reason is kept for the summary" "$(inp "$1" '.baseWhy' | grep -c "$2")" 1
  [[ ! -e "$d/$1/observability/hangar-prod__prod.base-inject.json" ]] || { echo "FAIL 2. $1: base values were written for a Git base"; fail=1; }
}
plan norec '[]'; git_why norec "no healthy release record"
plan onlyprop "[$(rec release-tracking-r1 proposed '' "$(inputs ${C_OLD} v0.3.173)"), $(rec release-tracking-r2 merged '' "$(inputs ${C_OLD} v0.3.173)")]"; git_why onlyprop "no healthy release record"
plan old "[$(rec release-tracking-r1 healthy ${T_OLD} '')]"; git_why old "no render inputs"
plan oldnewer "[$(rec release-tracking-r1 healthy ${T_OLD} "$(inputs ${C_OLD} v0.3.173)"), $(rec release-tracking-r2 healthy ${T_NEW} '')]"; git_why oldnewer "release-tracking-r2) has no render inputs"
plan unread "[$(rec release-tracking-r1 healthy ${T_OLD} "$(inputs ${C_OLD} v0.3.173)")]" KFAIL=1; git_why unread "could not be read"
plan junk "[$(rec release-tracking-r1 healthy ${T_OLD} 'raw:not json {')]"; git_why junk "not of the expected shape"
plan junk2 "[$(rec release-tracking-r1 healthy ${T_OLD} 'raw:[1,2]')]"; git_why junk2 "not of the expected shape"
plan toolarge "[$(rec release-tracking-r1 healthy ${T_OLD} "$(inputs ${C_OLD} v0.3.173 "$(jq -nc '{chart: {repoURL: "'${REPO}'", path: ("a" * 1600), resolvedCommit: "'${C_OLD}'", targetRevision: "t"}}')")")]"; git_why toolarge "not of the expected shape"
plan nocommit "[$(rec release-tracking-r1 healthy ${T_OLD} "$(inputs ${C_OLD} v0.3.173 | jq -c 'del(.chart.resolvedCommit)')")]"; git_why nocommit "name no commit"
plan tagonly "[$(rec release-tracking-r1 healthy ${T_OLD} "$(inputs main v0.3.173)")]"; git_why tagonly "name no commit"
# coordinates the chart-source guard refuses: nothing is fetched for the base
plan badhost "[$(rec release-tracking-r1 healthy ${T_OLD} "$(inputs ${C_OLD} v0.3.173 '{"chart":{"repoURL":"https://evil.example/o/r","path":"c","targetRevision":"v1","resolvedCommit":"'${C_OLD}'"}}')")]"
git_why badhost "not an allowed chart source"
expect "2. badhost: only the head's chart is fetched" "$(wc -l < "$d/badhost/commits" | tr -d ' ')" 0
plan ocirepo "[$(rec release-tracking-r1 healthy ${T_OLD} "$(inputs ${C_OLD} v0.3.173 '{"chart":{"repoURL":"oci://ghcr.io/o/charts","chart":"app","targetRevision":"v1","resolvedCommit":"'${C_OLD}'"}}')")]"
git_why ocirepo "not of the expected shape"
plan gitfail "[$(rec release-tracking-r1 healthy ${T_OLD} "$(inputs ${C_OLD} v0.3.173)")]" GIT_FAIL=1; git_why gitfail "could not be fetched"
# hostile text in the record: refused by shape, whatever it tries
for h in '.chart.repoURL = "https://github.com/o/r;touch pwned"' '.chart.path = "../../etc"' '.chart.path = "/etc"' '.chart.resolvedCommit = "$(touch pwned)"' \
         '.chart.targetRevision = 5' '.observability.runtime = "a\nb"' '.observability.namespace = "x\" y: 1"' '.serviceNamespacePattern = "p\nq: 1"' \
         '.serviceNamespacePattern = {"a":1}' '.chart.resolvedCommit += "\n"' '.evil = "x"' '.chart.evil = "x"' '.observability.extra = "x"'; do
  plan hostile "[$(rec release-tracking-r1 healthy ${T_OLD} "$(inputs ${C_OLD} v0.3.173 | jq -c "${h}")")]"
  expect "2. a record with ${h}: the base is Git" "$(inp hostile '.pinSource.base') $(cat "$d/hostile/rc")" "git 0"
  [[ ! -e pwned && ! -e "$d/hostile/pwned" ]] || { echo "FAIL 2. a value was executed"; fail=1; rm -f pwned; }
  grep -q "pwned" "$d/hostile/plan.log" && { echo "FAIL 2. a refused value was printed"; fail=1; }
done

# ---- 3. the render task, real helm ----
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
printf 'observability: {"namespace": "now", "instrumentation": "now/auto", "runtime": "java"}\n' > "$P/observability/hangar-prod__prod.yaml"
printf 'head=true\nbase=release\n' > "$P/observability/hangar-prod__prod.inject"
printf '%s\n' '{"serviceNamespacePattern":"{type}-{app}-{env}","observability":{"namespace":"then","instrumentation":"then/auto","runtime":"java"}}' > "$P/observability/hangar-prod__prod.base-inject.json"
gate_chain "$d/task.yaml" "$d/rtask.yaml" clearance-gate "$W" app
expect "3. render and ingest succeed" "$(cat "$W/render.rc")$(cat "$W/ingest.rc")" 00
c="$W/eval/hangar-prod__prod/change.json"
expect "3. an object the new chart adds is added in the diff (the base renders with the recorded older chart)" "$(jq -r '[.objects[] | select(.kind == "ConfigMap") | .op] | join(",")' "$c" 2>/dev/null)" added
expect "3. the objects both charts render are unchanged" "$(jq -r '[.objects[] | select(.kind != "ConfigMap") | .op] | unique | join(",")' "$c" 2>/dev/null)" unchanged
bi="$W/rtmp/scratch/injected.hangar-prod.prod.base.yaml"; hi="$W/rtmp/scratch/injected.hangar-prod.prod.yaml"
expect "3. the base's values are the record's, the head's the cluster's now" "$(yq -o=json -I0 '[.observability.namespace, .serviceNamespacePattern]' "$bi") $(yq -o=json -I0 '[.observability.namespace, .serviceNamespacePattern]' "$hi")" \
  '["then","{type}-{app}-{env}"] ["now","{type}-{app}-{env}"]'
# only the keys the record has
printf '%s\n' '{"observability":{"namespace":"then","instrumentation":"","runtime":"java"}}' > "$P/observability/hangar-prod__prod.base-inject.json"
gate_chain "$d/task.yaml" "$d/rtask.yaml" clearance-gate "$W" app
expect "3. no serviceNamespacePattern in the record: none in the base, and the block as recorded (empty keys kept)" "$(grep -c '^serviceNamespacePattern' "$bi") $(yq -o=json -I0 '.observability' "$bi")" '0 {"namespace":"then","instrumentation":"","runtime":"java"}'
printf '%s\n' '{}' > "$P/observability/hangar-prod__prod.base-inject.json"
gate_chain "$d/task.yaml" "$d/rtask.yaml" clearance-gate "$W" app
expect "3. a record with neither: the base gets neither" "$(grep -cE '^(serviceNamespacePattern|observability):' "$bi")" 0
# text that would break a YAML line if it were pasted in: it is encoded, so it stays one value
printf '%s\n' "$(jq -nc '{serviceNamespacePattern: "p\nbad: 1", observability: {namespace: "a\" b: c", instrumentation: "x: y", runtime: "z # w"}}')" > "$P/observability/hangar-prod__prod.base-inject.json"
gate_chain "$d/task.yaml" "$d/rtask.yaml" clearance-gate "$W" app
expect "3. hostile text stays inside its own value (the file has no key but the known ones)" "$(yq -o=json -I0 '[keys | sort | join(",")]' "$bi" | grep -o 'bad' | wc -l | tr -d ' ') $(yq -o=json -I0 '.observability | keys | sort | join(",")' "$bi")" '0 "instrumentation,namespace,runtime"'
expect "3. ... and the value itself is what the record said" "$(yq -o=json -I0 '.serviceNamespacePattern' "$bi")" '"p\nbad: 1"'
# a base-inject file that is not an object, or has the wrong types: nothing is injected from it, the render does not run on it
printf '%s\n' '[1]' > "$P/observability/hangar-prod__prod.base-inject.json"
gate_chain "$d/task.yaml" "$d/rtask.yaml" clearance-gate "$W" app
expect "3. a base-inject file that is not an object fails the environment (never rendered half)" "$([[ "$(cat "$W/render.rc")" != 0 ]] && echo failed)" failed
# with base=git the file is not read at all
printf 'head=true\nbase=false\n' > "$P/observability/hangar-prod__prod.inject"
gate_chain "$d/task.yaml" "$d/rtask.yaml" clearance-gate "$W" app
expect "3. base=false (a Git base on a chart that is not the default): nothing injected, the file is ignored" "$(cat "$W/render.rc")$(grep -cE '^(serviceNamespacePattern|observability):' "$bi")" 00

# ---- 4. the PR comment says which base was used ----
helm template t "${CATALOG}" -f "${V}" --show-only templates/tasks/clearance-gate.yaml > "$d/gate.yaml"
yq '.spec.steps[] | select(.name == "register") | .script' "$d/gate.yaml" \
  | sed -e "s|/work|$d/rw|g" -e "s|\$(results.outcome.path)|$d/outcome|" -e "s|\$(results.findings-summary.path)|$d/summary|" -e "s|\$(results.change-ids.path)|$d/ids|" \
        -e "s|\$(results.joins.path)|$d/joins|" -e "s|/var/run/secrets/clearance|$d/secret|" > "$d/register.sh"
mkdir -p "$d/secret" "$d/rw/eval/hangar-prod-prod" "$d/rw/observability" "$d/rbin"; echo tok > "$d/secret/clearance-token"; echo plan > "$d/rw/plan.txt"
echo '{"ci":"pass","total":0,"open":[],"failed":[],"wait":{"outcome":"complete"}}' > "$d/rw/checks-detail.json"
echo '{"cluster":"hangar-prod","env":"prod","pr":7,"treeDigest":"sha256:feed"}' > "$d/rw/eval/hangar-prod-prod/change.json"
printf '#!/usr/bin/env bash\nprintf "%%s\\n200" %s\n' "'"'{"id":"chg-1","state":"cleared","tier":1,"tree_digest":"sha256:feed","reasons":[],"requirement":null,"approvals":[],"cleared_by":"policy","deny_reason":null,"expires_at":"2026-12-30T00:00:00Z"}'"'" > "$d/rbin/curl"
printf '#!/usr/bin/env bash\n:\n' > "$d/rbin/kubectl"; chmod +x "$d/rbin/"*
summary() { # <inputs.json content>: the comment the register step writes
  printf '%s\n' "$1" > "$d/rw/observability/hangar-prod__prod.inputs.json"
  PATH="$d/rbin:${PATH}" APP_NAME=shop CLEARANCE_URL=http://clearance TOWER_URL= PIPELINE_RUN= REPO_URL=https://github.com/o/gitops-shop.git PR_NUMBER=7 NAMESPACE=n \
    bash "$d/register.sh" > "$d/register.out" 2>&1 || { echo "FAIL: register exited non-zero"; fail=1; }
  grep -A2 "Base of the diff" "$d/rw/report.md" 2>/dev/null | tr '\n' ' '
}
out="$(summary '{"cluster":"hangar-prod","env":"prod","pinSource":{"head":"git","base":"release"},"baseRecord":"release-tracking-r1","baseWhy":""}')"
expect "4. a release base is named, with its record" "$(grep -c 'base side: the inputs of release record `release-tracking-r1`' <<<"${out}")" 1
out="$(summary '{"cluster":"hangar-prod","env":"prod","pinSource":{"head":"git","base":"git"},"baseRecord":"","baseWhy":"no healthy release record for this environment"}')"
expect "4. a Git base says why" "$(grep -c 'base side: Git (no healthy release record for this environment)' <<<"${out}")" 1

[[ "${fail}" == 0 ]] && echo "PASS clearance_gate_release_base_test" || { echo "FAILED (KEEP=1 keeps ${d})"; exit 1; }
