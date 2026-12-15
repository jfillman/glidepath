#!/usr/bin/env bash
# Render parity with Clearance's Argo CD plugin (jfillman/clearance providers/argocd/cmp, docs/gate.md "G-ARGO-4").
# The plugin renders `helm template <Application> <chart> --namespace <destination>` (Application = <app>-<env>) with
# the gitops value files and the platform's injected values; a PR's clearance is found at sync time only if the
# clearance-gate task renders the same tree. This runs the task's render step against the plugin's recorded gate-api
# prod fixture (fixtures/clearance-parity; helm is a stand-in that returns the recorded render and keeps its arguments
# and injected values) and holds: the release name, the namespace, the value files, the injected values (equal to the
# plugin's injected.json, and with observability when the cluster sets it), and the tree and every object digest in
# the change request (equal to tekton.json), with every rendered object listed (unchanged ones marked). Since rendering
# moved to the token-less render-manifests task, "the render step" is the chain the Pipeline runs: the gate's publish step,
# render-manifests, then the gate's ingest step (which reads the render as data and builds the change request).
# The observability inputs (the fetch step's per-environment block: runtime from the environment's identity.yaml, the cluster's
# own namespace and instrumentation, failing closed when the broker's answer does not account for them) run against a stub broker,
# and, with the real airframe-application chart at a pinned tag (AIRFRAME_CHART, or cloned from AIRFRAME_REPO_URL; the cases are
# skipped without it, a failure under CI), the gate's tree is held equal to a CMP-style render of the Application's own inputs.
# Needs yq, jq, python3 + pyyaml, helm (to render the task).
# Usage: charts/glidepath-catalog/tests/clearance_gate_parity_test.sh
set -u
cd "$(dirname "$0")/../../.."
# The register step evals the protection library from its environment (files/lib/protection.sh).
PROTECTION_LIB="$(cat charts/glidepath-catalog/files/lib/protection.sh)"; export PROTECTION_LIB
fx="$(pwd)/charts/glidepath-catalog/tests/fixtures/clearance-parity"
fail=0
d="$(mktemp -d)"
trap '[[ -n "${KEEP:-}" ]] || rm -rf "$d"' EXIT
helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml \
  --show-only templates/tasks/clearance-gate.yaml > "$d/task.yaml" || { echo "FAIL: render"; exit 1; }
# The gate's fetch side (classify, fetch, publish) is its own Task, the decide side (ingest, admission, register, report) this one.
helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml \
  --show-only templates/tasks/clearance-gate-fetch.yaml > "$d/ftask.yaml" || { echo "FAIL: render (clearance-gate-fetch)"; exit 1; }
helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml \
  --show-only templates/tasks/render-manifests.yaml > "$d/rtask.yaml" || { echo "FAIL: render (render-manifests)"; exit 1; }
mkdir -p "$d/bin"
# The stand-in helm: keeps `helm <args>` and answers with the recorded render. A render of the base tree (a path under
# /base/) gets the Rollout's replicas changed, so one object differs and five are unchanged.
cat > "$d/bin/helm" <<'EOF'
#!/usr/bin/env bash
n=$(( $(ls "${WORK}"/helm-*.args 2>/dev/null | wc -l) + 1 ))
printf '%s\n' "$@" > "${WORK}/helm-${n}.args"
if [[ " $* " == *" ${VOL}/inputs/base/"* ]]; then sed 's/^  replicas: 1$/  replicas: 3/' "${FIXTURE}/head.yaml"; else cat "${FIXTURE}/head.yaml"; fi
EOF
chmod +x "$d/bin/helm"
expect() { # <name> <got> <want>
  if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fail=1; fi
}
# The paths the steps hardcode, moved under a scenario (one pass, by name): /work /out /rendered /trusted /publish.
loc() { # <work> <out> <rendered> <trusted> <publish>   (the script on stdin)
  sed -E "s#/(work|out|rendered|trusted|publish)([^A-Za-z0-9_-]|\$)#@@\1@@\2#g" \
    | sed -e "s#@@work@@#$1#g" -e "s#@@out@@#$2#g" -e "s#@@rendered@@#$3#g" -e "s#@@trusted@@#$4#g" -e "s#@@publish@@#$5#g" \
          -e "s#/opt/airframe/charts/airframe-application#${REAL_CHART:-/chart}#g"
}
sstep() { # <task file> <step name>
  yq ".spec.steps[] | select(.name == \"$2\") | .script" "$1"
}
step() { # <index> <work dir>: a step of the gate Task with /work moved (the fetch step's blocks, register, report)
  yq ".spec.steps[$1].script" "$d/task.yaml" | sed -e "s#/work#$2#g" > "$2/step$1.sh"
}
# pipe <scenario> [VAR=value ...]: what the Pipeline does with what the fetch step left in $d/<scenario> (its /work): the gate's
# publish step onto the run's volume ($d/<scenario>/vol), render-manifests (reads vol/inputs, writes vol/rendered), then the gate's
# ingest step in a fresh pod ($d/<scenario>/w is its /work: what the old render step left in /work/eval is in w/eval). Leaves
# render.rc and ingest.rc (the exit codes of the render task and of the ingest step) and their logs.
pipe() {
  local s="$1"; shift
  local W="$d/$s"
  export WORK="$W" FIXTURE="$fx"
  local V="$d/vol-$s"; export VOL="$V"   # outside $W: $W is the fetch step's /work, which publish copies
  rm -rf "$V" "$W/w" "$W/rtmp"; mkdir -p "$V"
  sstep "$d/ftask.yaml" publish | loc "$W" x x x "$V" > "$d/publish-$s.sh"
  ( cd "$W" && PHASE=fetch PIPELINE_RUN=run-1 bash "$d/publish-$s.sh" ) > "$d/publish-$s.log" 2>&1
  echo $? > "$W/publish.rc"   # a failed publish is never a passing handoff, whatever the later steps do
  [[ "$(cat "$W/publish.rc")" == 0 ]] || { echo "FAIL $s: publish failed:"; cat "$d/publish-$s.log"; fail=1; }
  mkdir -p "$W/w" "$W/rtmp"
  sstep "$d/rtask.yaml" render | loc "$V/inputs" "$V/rendered" x x x > "$W/render.sh"
  local rpath="$d/bin:$PATH"; [[ -n "${REAL_CHART:-}" ]] && rpath="$PATH"   # a real chart is rendered by the real helm
  ( cd "$W" && PATH="${rpath}" RENDER_TMP="$W/rtmp" PROFILE=clearance-gate PIPELINE_RUN=run-1 RENDER_CPU_SECONDS=60 RENDER_MAX_FILE_KB=32768 \
      RENDER_MAX_ENVIRONMENTS=50 APP_NAME=gate-api NAMESPACE=app-gate-api-cicd bash "$W/render.sh" ) > "$W/render.log" 2>&1
  echo $? > "$W/render.rc"
  sstep "$d/task.yaml" ingest | loc "$W/w" x "$V/rendered" "$V/trusted" x > "$W/ingest.sh"
  ( cd "$W/w" && env PATH="$d/bin:$PATH" PHASE=decide PIPELINE_RUN=run-1 GATE=clearance-gate APP_NAME=gate-api NAMESPACE=app-gate-api-cicd \
      RENDER_ONLY=false "$@" bash "$W/ingest.sh" ) > "$W/ingest.log" 2>&1
  echo $? > "$W/ingest.rc"
}
run() { # <scenario> [observability.yaml content]: lays out what the fetch step leaves, then runs the chain
  export WORK="$d/$1" FIXTURE="$fx"
  mkdir -p "$WORK/repo" "$WORK/base"
  cp -R "$fx/hangar-prod" "$WORK/repo/"; cp -R "$fx/hangar-prod" "$WORK/base/"
  mkdir -p "$WORK/observability" "$WORK/policies"; : > "$WORK/policies/unreadable"
  : > "$WORK/observability/hangar-prod__prod.yaml"; [[ -n "${2:-}" ]] && printf '%s\n' "$2" > "$WORK/observability/hangar-prod__prod.yaml"
  echo '{"ttlDays": 3}' > "$WORK/clearance.json"
  jq -n '{owner: "jfillman", repo: "gitops-gate-api", pr: 7, head: ("a" * 40), base: ("b" * 40), author: "dana",
    files: [{filename: "hangar-prod/prod/release.yaml", status: "modified", additions: 1, deletions: 1}], looksAgent: false,
    provenance: null, checkRuns: [], checksWait: {outcome: "complete"}, policyCommit: ""}' > "$WORK/meta.json"
  echo "hangar-prod|prod|default|true|default" > "$WORK/plan.txt"; echo 2 > "$WORK/plan.version"
  pipe "$1"
  [[ "$(cat "$WORK/render.rc")$(cat "$WORK/ingest.rc")" == 00 ]] || { echo "-- $1: render log:"; cat "$WORK/render.log"; echo "-- ingest log:"; cat "$WORK/ingest.log"; }
}
change() { echo "$d/$1/w/eval/hangar-prod__prod/change.json"; }
inj() { echo "$d/$1/rtmp/scratch/injected.hangar-prod.prod.yaml"; }

run plain
w="$d/plain"
expect "render exit" "$(cat "$w/render.rc")$(cat "$w/ingest.rc")" 00
# head is the first helm call, base the second: <template> <release> <chart> --namespace <ns> -f ... -f injected
expect "release name is <app>-<env> (the Application's)" "$(sed -n 2p "$w/helm-1.args")" gate-api-prod
expect "namespace is the destination" "$(sed -n 5p "$w/helm-1.args")" app-gate-api-prod
expect "value files, then the injected values last" "$(sed -n '6,$p' "$w/helm-1.args" | sed "s#$VOL/inputs/repo/##; s#$(inj plain)#INJECTED#" | paste -sd' ' -)" \
  "-f hangar-prod/prod/values.yaml -f hangar-prod/prod/release.yaml -f INJECTED"
expect "the base renders with the same release name" "$(sed -n 2p "$w/helm-2.args")" gate-api-prod
expect "injected values equal the plugin's" \
  "$(yq -o=json -I0 'sort_keys(..)' "$(inj plain)")" "$(jq -S -c . "$fx/injected.json")"
c="$(change plain)"
expect "tree equals the recorded Tekton tree" "$(jq -r .treeDigest "$c")" "$(jq -r .tree "$fx/tekton.json")"
expect "every rendered object is listed" "$(jq '.objects | length' "$c")" "$(jq '.objects | length' "$fx/tekton.json")"
expect "per-object digests equal the recorded ones" \
  "$(jq -S -c '[.objects[] | {key: "\(.apiVersion)/\(.kind)/\(.namespace)/\(.name)", value: .digest}] | from_entries' "$c")" "$(jq -S -c .objects "$fx/tekton.json")"
expect "the changed object is marked changed" "$(jq -r '[.objects[] | select(.op == "changed") | .kind] | join(",")' "$c")" Rollout
expect "the others are marked unchanged" "$(jq '[.objects[] | select(.op == "unchanged")] | length' "$c")" 5

run obs 'observability:
  namespace: "observability"
  instrumentation: "observability/auto"
  runtime: "python"'
w="$d/obs"
expect "observability: render exit" "$(cat "$w/render.rc")$(cat "$w/ingest.rc")" 00
expect "observability is in the injected values, as the ApplicationSet gives it" \
  "$(yq -o=json -I0 'sort_keys(..)' "$(inj obs)")" \
  "$(jq -S -c '. + {observability: {namespace: "observability", instrumentation: "observability/auto", runtime: "python"}}' "$fx/injected.json")"

# The fetch step's observability inputs, per ENVIRONMENT, run against a stub broker (/policy-bundle) on a plan of several clusters.
# The runtime is the environment's identity.yaml as the broker reads it (never one ConfigMap value for every cluster); the cluster's
# own namespace and instrumentation come from its cluster-defaults.yaml; an environment whose facts the answer does not account for
# is marked unreadable (the render step fails it), never rendered without the block Argo CD injects.
# fetch_facts <dir> : runs the fetch step's policy-bundle and observability blocks (cut from the rendered Task, with policy_bundle_fetch)
# in <dir> as /work, the broker answering each cluster from <dir>/broker/<cluster>.json (none: HTTP 502). The broker's own fields it
# does not care about are filled in. Needs <dir>/plan.txt; dev_cluster and runtime (the ConfigMap's) come from the caller.
fetch_facts() {
  local w="$1"
  mkdir -p "$w/policies" "$w/observability" "$w/stub" "$w/broker"
  : > "$w/policies/unreadable"; [[ -e "$w/observability/dev-values.yaml" ]] || : > "$w/observability/dev-values.yaml"
  cat > "$w/stub/curl" <<'CURL'
#!/usr/bin/env bash
# the broker's /policy-bundle: the request's cluster picks the answer
while (( $# )); do [[ "$1" == -d ]] && { req="$2"; break; }; shift; done
c="$(jq -r .cluster <<<"${req}")"; echo "${req}" > "${BROKER_DIR}/${c}.request"
if [[ -f "${BROKER_DIR}/${c}.json" ]]; then
  jq -c '{repoURL: "https://example.test/o/r", path: "p", revision: "main", commit: "0123456789abcdef0123", files: 0, documents: []} + .' "${BROKER_DIR}/${c}.json"; printf '\n200'
else printf '{"error":"not configured"}\n502'; fi
CURL
  chmod +x "$w/stub/curl"
  { sed "s#/work#$w#g; s#/var/run/secrets/policy-bundle#$w/stub#g" "$(pwd)/charts/glidepath-catalog/files/lib/policy-eval.sh"
    # step 1 of planning (the policy bundles, before the plan), then the observability inputs; the plan is the test's own (plan.txt)
    echo 'eval "${PROTECTION_LIB}"; envs_json="[]"; CLEARANCE_URL=http://clearance'
    echo "awk -F'|' '\$4 == \"true\" {print \$1\"|\"\$2}' $w/plan.txt > $w/envs.txt"
    yq '.spec.steps[] | select(.name == "fetch") | .script' "$d/ftask.yaml" | sed "s#/work#$w#g" \
      | awk '/# Planning, step 1/ {p=1} p {print} /^done < .*protected-clusters.txt$/ {p=0}'
    # a plan row the test has no chart for is on the default chart: what cicd.yaml names and what the gate rendered
    echo "while IFS='|' read -r c e _; do [[ -e $w/chart-resolved/\${c}__\${e}.json ]] || { mkdir -p $w/chart-resolved; jq -nc --arg r \"\${DEFAULT_CHART_REPO_URL}\" --arg p \"\${DEFAULT_CHART_PATH}\" --arg v \"\${DEFAULT_CHART_REVISION}\" '{repoURL: \$r, path: \$p, targetRevision: \$v} as \$x | {head: \$x, base: \$x, cicd: \$x}' > $w/chart-resolved/\${c}__\${e}.json; }; done < $w/plan.txt"
    yq '.spec.steps[] | select(.name == "fetch") | .script' "$d/ftask.yaml" | sed "s#/work#$w#g" \
      | awk '/# What each protected environment.s destination cluster/ {p=1} /# Who proposed it/ {p=0} p {print}'; } > "$w/pick.sh"
  [[ -s "$w/pick.sh" ]] || { echo "FAIL: the fetch step's observability block was not found"; fail=1; return 1; }
  echo stub > "$w/stub/policy-bundle-token"; mkdir -p "$w/chart-resolved"
  ( cd "$w" && PATH="$w/stub:$PATH" BROKER_DIR="$w/broker" POLICY_BUNDLE_URL=http://broker.test/policy-bundle owner=o APP_NAME=gate-api \
      DEFAULT_CHART_REPO_URL=https://example.test/o/airframe.git DEFAULT_CHART_PATH=charts/airframe-application DEFAULT_CHART_REVISION=v0.3.173 \
      bash "$w/pick.sh" ) > "$w/pick.log" 2>&1 || { echo "FAIL: the observability block exited non-zero:"; cat "$w/pick.log"; fail=1; }
}
obs() { yq -o=json -I0 .observability "$1" 2>/dev/null; }   # the block a file appends to the injected values
w="$d/clusters"; mkdir -p "$w/broker" "$w/observability"
printf 'hangar-dev|prod|default|true|default\nhangar-prod|prod|default|true|default\nhangar-qa|prod|default|true|default\nhangar-lab|prod|default|true|default\nhangar-old|prod|default|true|default\nhangar-bad|prod|default|true|default\nhangar-absent|prod|default|true|default\nhangar-other|prod|default|true|default\nhangar-noid|prod|default|true|default\nhangar-stage|prod|default|false|default\n' > "$w/plan.txt"
printf 'observability:\n  namespace: "dev-obs"\n  instrumentation: "dev-obs/auto"\n  runtime: "python"\n' > "$w/observability/dev-values.yaml"
# prod: its own facts, the environment's runtime from identity.yaml (java), and an Application pin (v0.3.173) that is the gate's chart
echo '{"clusterDefaults":true,"observability":{"namespace":"obs-prod","instrumentation":"obs-prod/hangar"},"defaultChart":{"repoURL":"https://example.test/o/airframe.git","path":"charts/airframe-application","targetRevision":"v0.3.173"},"identity":{"runtimes":{"prod":"java"},"charts":{}}}' > "$w/broker/hangar-prod.json"
# qa: sets no observability and the environment has no runtime: nothing is injected, as Argo CD's empty block is
echo '{"clusterDefaults":true,"identity":{"runtimes":{"prod":""},"charts":{}}}' > "$w/broker/hangar-qa.json"
# old: a broker older than glidepath#319 (no clusterDefaults, no identity): fails closed as too old (the legacy fallback was removed)
echo '{"observability":{"namespace":"obs-old","instrumentation":"obs-old/hangar"}}' > "$w/broker/hangar-old.json"
# bad: cluster-defaults.yaml exists but cannot be read: the broker says so, and the gate fails closed
echo '{"clusterDefaults":false,"clusterDefaultsError":"cluster-defaults.yaml does not parse"}' > "$w/broker/hangar-bad.json"
# noid: the facts are there but the broker has no tenants repository for the cluster, so no identity.yaml
echo '{"clusterDefaults":true,"observability":{"namespace":"obs","instrumentation":"obs/hangar"}}' > "$w/broker/hangar-noid.json"
# absent: the broker found no cluster-defaults.yaml (an explicit clusterDefaults:false): unreadable, never the older-broker fallback or "sets none"
echo '{"clusterDefaults":false,"identity":{"runtimes":{"prod":"java"},"charts":{}}}' > "$w/broker/hangar-absent.json"
# other: identity.yaml files exist for other environments only, not for prod: the gate does not substitute an empty runtime
echo '{"clusterDefaults":true,"observability":{"namespace":"obs","instrumentation":"obs/hangar"},"identity":{"runtimes":{"staging":"java"},"charts":{}}}' > "$w/broker/hangar-other.json"
# (hangar-lab has no answer: the broker fails)
dev_cluster=hangar-dev runtime=python fetch_facts "$w"
expect "two clusters: the control-plane cluster without an identity answer uses the ConfigMap's block and runtime" \
  "$(obs "$w/observability/hangar-dev__prod.yaml")" '{"namespace":"dev-obs","instrumentation":"dev-obs/auto","runtime":"python"}'
expect "two clusters: another cluster uses its own facts and the ENVIRONMENT's runtime (identity.yaml), not the ConfigMap's python" \
  "$(obs "$w/observability/hangar-prod__prod.yaml")" '{"namespace":"obs-prod","instrumentation":"obs-prod/hangar","runtime":"java"}'
expect "two clusters: the broker is asked for the app's identity" "$(jq -r .app "$w/broker/hangar-prod.request")" gate-api
expect "two clusters: another cluster's block can be appended to the injected values" \
  "$({ printf 'appName: a\nnamespace:\n  labels:\n    x: "y"\n'; cat "$w/observability/hangar-prod__prod.yaml"; } | yq -o=json -I0 .observability.namespace)" '"obs-prod"'
expect "two clusters: a cluster that sets none, with no runtime, injects nothing" "$(wc -c < "$w/observability/hangar-qa__prod.yaml" | tr -d ' ')" 0
[[ ! -e "$w/observability/hangar-qa__prod.yaml.unreadable" ]] && echo "ok   two clusters: a cluster that sets none is not unreadable" || { echo "FAIL qa unreadable"; fail=1; }
for c in lab old bad noid absent other; do
  [[ -s "$w/observability/hangar-${c}__prod.yaml.unreadable" ]] && echo "ok   two clusters: hangar-${c} fails closed ($(head -c 90 "$w/observability/hangar-${c}__prod.yaml.unreadable")...)" || { echo "FAIL hangar-${c} is not marked unreadable"; fail=1; }
done
expect "old broker: no observability block is written" "$(wc -c < "$w/observability/hangar-old__prod.yaml" | tr -d ' ')" 0
[[ ! -e "$w/observability/hangar-old__prod.inputs.json" ]] && echo "ok   old broker: no render inputs are recorded" || { echo "FAIL old broker has render inputs"; fail=1; }
expect "old broker: the reason says the broker is too old" "$(grep -c 'the broker is too old' "$w/observability/hangar-old__prod.yaml.unreadable")" 1
expect "no legacy fallback is ever taken" "$(grep -c 'legacy observability fallback' "$w/pick.log")" 0
expect "render inputs carry no legacyFallback field" "$(jq 'has("legacyFallback")' "$w/observability/hangar-prod__prod.inputs.json")" false
[[ ! -e "$w/observability/hangar-stage__prod.yaml" ]] && echo "ok   two clusters: an unregistered environment has no inputs" || { echo "FAIL unregistered environment"; fail=1; }
expect "render inputs are recorded: runtime, its source, parity with the pinned chart" \
  "$(jq -r '[.runtime, .runtimeSource, .chartParity, .observability.namespace] | join(",")' "$w/observability/hangar-prod__prod.inputs.json")" "java,identity.yaml,match,obs-prod"
expect "clusterDefaults:false is not reported as a too-old broker" "$(grep -c 'the broker is too old' "$w/pick.log")" 1   # only hangar-old
# the Application's pin is compared on every coordinate: the same repository and revision at another path differs
echo '{"clusterDefaults":true,"observability":{"namespace":"o","instrumentation":"o/h"},"identity":{"runtimes":{"prod":"java"},"charts":{"prod":{"path":"charts/other"}}}}' > "$w/broker/hangar-prod.json"
dev_cluster=hangar-dev runtime=python fetch_facts "$w"
expect "a pin with another path is a mismatch" "$(jq -r .chartParity "$w/observability/hangar-prod__prod.inputs.json")" differs
# an own chart (deploy.chart) is compared with the pin too
mkdir -p "$w/chart-resolved"; echo '{"cicd":{"repoURL":"https://example.test/o/airframe.git","path":"charts/airframe-application","targetRevision":"v0.3.1"}}' > "$w/chart-resolved/hangar-prod__prod.json"
printf 'hangar-dev|prod|default|true|default\nhangar-prod|prod|/work/charts/1/charts/airframe-application|true|default\n' > "$w/plan2.txt"; cp "$w/plan.txt" "$w/plan.bak"; cp "$w/plan2.txt" "$w/plan.txt"
echo '{"clusterDefaults":true,"observability":{"namespace":"o","instrumentation":"o/h"},"defaultChart":{"repoURL":"https://example.test/o/airframe.git","path":"charts/airframe-application","targetRevision":"v0.3.173"},"identity":{"runtimes":{"prod":"java"},"charts":{}}}' > "$w/broker/hangar-prod.json"
dev_cluster=hangar-dev runtime=python fetch_facts "$w"
expect "an own chart at another revision than the Application's pin is a mismatch" "$(jq -r .chartParity "$w/observability/hangar-prod__prod.inputs.json")" differs
echo '{"cicd":{"repoURL":"https://example.test/o/airframe","path":"charts/airframe-application","targetRevision":"v0.3.173"}}' > "$w/chart-resolved/hangar-prod__prod.json"
dev_cluster=hangar-dev runtime=python fetch_facts "$w"
expect "an own chart equal to the pin (a trailing .git aside) matches" "$(jq -r .chartParity "$w/observability/hangar-prod__prod.inputs.json")" match
cp "$w/plan.bak" "$w/plan.txt"
echo '{"clusterDefaults":true,"observability":{"namespace":"o","instrumentation":"o/h"},"identity":{"runtimes":{"prod":"java"},"charts":{"prod":{"targetRevision":"v0.3.179"}}}}' > "$w/broker/hangar-prod.json"
# an Application pinned to another chart than the gate's default is recorded as differing (the register step warns)
echo '{"clusterDefaults":true,"observability":{"namespace":"o","instrumentation":"o/h"},"identity":{"runtimes":{"prod":"java"},"charts":{"prod":{"targetRevision":"v0.3.179"}}}}' > "$w/broker/hangar-prod.json"
dev_cluster=hangar-dev runtime=python fetch_facts "$w"
expect "an Application pin other than the gate's chart is recorded" "$(jq -r .chartParity "$w/observability/hangar-prod__prod.inputs.json")" differs
# the control-plane cluster too: identity.yaml wins over the ConfigMap when the broker answers with it
echo '{"clusterDefaults":true,"observability":{"namespace":"dev-obs","instrumentation":"dev-obs/auto"},"identity":{"runtimes":{"prod":"java"},"charts":{}}}' > "$w/broker/hangar-dev.json"
dev_cluster=hangar-dev runtime=python fetch_facts "$w"
expect "the control-plane cluster: identity.yaml's runtime wins over the ConfigMap's" "$(obs "$w/observability/hangar-dev__prod.yaml" | jq -r .runtime)" java
# the control-plane cluster is exempt from the broker-age check: an old broker's answer (no clusterDefaults) still renders from the ConfigMap
echo '{"observability":{"namespace":"obs-old","instrumentation":"obs-old/hangar"}}' > "$w/broker/hangar-dev.json"
dev_cluster=hangar-dev runtime=python fetch_facts "$w"
expect "control plane, old broker: the ConfigMap's block and runtime" "$(obs "$w/observability/hangar-dev__prod.yaml")" '{"namespace":"dev-obs","instrumentation":"dev-obs/auto","runtime":"python"}'
[[ ! -e "$w/observability/hangar-dev__prod.yaml.unreadable" ]] && echo "ok   control plane, old broker: not marked unreadable" || { echo "FAIL control plane, old broker marked unreadable"; fail=1; }
expect "control plane, old broker: the runtime source is the ConfigMap" "$(jq -r .runtimeSource "$w/observability/hangar-dev__prod.inputs.json")" configmap
expect "control plane, old broker: only the other old-broker cluster is reported too old" "$(grep -c 'the broker is too old' "$w/pick.log")" 1   # hangar-old only
# ... and neither the render task nor the gate renders/reads a marked environment's tree: Argo CD's would differ.
run unreadable-obs
w2="$d/unreadable-obs"; echo "the broker could not say" > "$w2/observability/hangar-prod__prod.yaml.unreadable"; rm -rf "$w2"/helm-*.args
pipe unreadable-obs
expect "unreadable observability: the render task did not render it" "$(ls "$w2"/helm-*.args 2>/dev/null | wc -l | tr -d ' ')" 0
expect "unreadable observability: the environment is render-failed" "$(cat "$w2/w/eval/hangar-prod__prod/status")" render-failed
expect "unreadable observability: the step fails" "$(cat "$w2/ingest.rc")" 1
grep -q "the broker could not say" "$w2/render.log" && echo "ok   unreadable observability: the log says why" || { echo "FAIL unreadable observability: no reason in the log"; fail=1; }

# The trusted ingest refuses an environment whose observability inputs were unreadable, whatever the (untrusted) render task says.
run ingest-marker
w3="$d/ingest-marker"; touch "$d/vol-ingest-marker/trusted/observability/hangar-prod__prod.yaml.unreadable" 2>/dev/null || { mkdir -p "$d/vol-ingest-marker/trusted/observability"; touch "$d/vol-ingest-marker/trusted/observability/hangar-prod__prod.yaml.unreadable"; }
rm -rf "$w3/w"; mkdir -p "$w3/w"
sstep "$d/task.yaml" ingest | loc "$w3/w" x "$d/vol-ingest-marker/rendered" "$d/vol-ingest-marker/trusted" x > "$w3/ingest2.sh"
( cd "$w3/w" && env PATH="$d/bin:$PATH" PHASE=decide PIPELINE_RUN=run-1 GATE=clearance-gate APP_NAME=gate-api NAMESPACE=app-gate-api-cicd RENDER_ONLY=false bash "$w3/ingest2.sh" ) > "$w3/ingest2.log" 2>&1
expect "ingest: a render the task calls ok is refused when the environment's observability marker exists" "$(cat "$w3/w/eval/hangar-prod__prod/status" 2>/dev/null) $(ls "$w3/w/eval/hangar-prod__prod/change.json" 2>/dev/null | wc -l | tr -d ' ')" "render-failed 0"

# --- The real chart: the gate's tree against a CMP-style render (what Argo CD's Clearance plugin renders: the chart at its pinned tag
# with the Application's own inputs, including observability.runtime), and the gate failing closed when it cannot know them. ---------
AIRFRAME_TAG="${AIRFRAME_TAG:-v0.3.173}"; AIRFRAME_REPO_URL="${AIRFRAME_REPO_URL:-https://github.com/jfillman/airframe.git}"
chart_dir="${AIRFRAME_CHART:-}"
if [[ -z "${chart_dir}" ]] && git clone -q --depth 1 --branch "${AIRFRAME_TAG}" "${AIRFRAME_REPO_URL}" "$d/airframe" 2>/dev/null; then
  chart_dir="$d/airframe/charts/airframe-application"
fi
if [[ ! -f "${chart_dir}/Chart.yaml" ]]; then
  if [[ -n "${CI:-}" ]]; then echo "FAIL: the airframe chart at ${AIRFRAME_TAG} is not available (AIRFRAME_CHART, or ${AIRFRAME_REPO_URL})"; fail=1
  else echo "SKIP the real-chart cases: no airframe chart (set AIRFRAME_CHART to charts/airframe-application at ${AIRFRAME_TAG})"; fi
else
  # tree_of <rendered yaml>: the tree digest of the gate (ingest: sha256 of the sorted "<apiVersion>/<kind>/<namespace>/<name>:<object digest>" lines)
  tree_of() {
    python3 - "$1" <<'PY'
import hashlib, json, sys, yaml
def digest(d): return hashlib.sha256(json.dumps(d, sort_keys=True, separators=(",", ":"), default=str).encode()).hexdigest()
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if isinstance(d, dict) and d.get("kind") and isinstance(d.get("metadata"), dict)]
key = lambda d: (d.get("apiVersion", ""), d["kind"], d["metadata"].get("namespace") or "", d["metadata"].get("name", ""))
print(hashlib.sha256("\n".join(sorted(f"{'/'.join(key(d))}:{digest(d)}" for d in docs)).encode()).hexdigest())
PY
  }
  # cmp_tree <runtime>: the Application's render. Its valuesObject is the injected values (the plugin's injected.json) plus the observability
  # block the ApplicationSet fills in; the value files are the gitops ones; release name and namespace are the Application's.
  cmp_tree() {
    { jq -r 'to_entries | map("\(.key): \(.value | tojson)") | .[]' "$fx/injected.json"
      echo "observability: {\"namespace\": \"obs-prod\", \"instrumentation\": \"obs-prod/hangar\", \"runtime\": \"$1\"}"; } > "$d/cmp-inj.yaml"
    helm template gate-api-prod "${chart_dir}" --namespace app-gate-api-prod -f "$fx/hangar-prod/prod/values.yaml" -f "$fx/hangar-prod/prod/release.yaml" -f "$d/cmp-inj.yaml" > "$d/cmp-$1.yaml" \
      && tree_of "$d/cmp-$1.yaml"
  }
  # runreal <scenario> <broker answer for hangar-prod> [ConfigMap runtime]: the fetch step's facts, then render-manifests with the real chart and ingest
  runreal() {
    local s="$1" cm_rt="${3:-}"
    export WORK="$d/$s" FIXTURE="$fx"
    mkdir -p "$WORK/repo" "$WORK/base" "$WORK/broker" "$WORK/observability"
    cp -R "$fx/hangar-prod" "$WORK/repo/"; cp -R "$fx/hangar-prod" "$WORK/base/"
    echo '{"ttlDays": 3}' > "$WORK/clearance.json"
    jq -n '{owner: "jfillman", repo: "gitops-gate-api", pr: 7, head: ("a" * 40), base: ("b" * 40), author: "dana",
      files: [{filename: "hangar-prod/prod/release.yaml", status: "modified", additions: 1, deletions: 1}], looksAgent: false,
      provenance: null, checkRuns: [], checksWait: {outcome: "complete"}, policyCommit: ""}' > "$WORK/meta.json"
    echo "hangar-prod|prod|default|true|default" > "$WORK/plan.txt"; echo 2 > "$WORK/plan.version"
    printf '%s\n' "$2" > "$WORK/broker/hangar-prod.json"
    # the control-plane cluster is another one (hangar-dev), whose ConfigMap carries a runtime that hangar-prod must NOT take
    dev_cluster=hangar-dev runtime="${cm_rt}" fetch_facts "$WORK"
    REAL_CHART="${chart_dir}" pipe "$s"
  }
  good='{"clusterDefaults":true,"observability":{"namespace":"obs-prod","instrumentation":"obs-prod/hangar"},"identity":{"runtimes":{"prod":"java"},"charts":{}}}'
  want_java="$(cmp_tree java)"; want_none="$(cmp_tree "")"
  [[ -n "${want_java}" && "${want_java}" != "${want_none}" ]] && echo "ok   the CMP-style renders with and without runtime differ (the case can tell them apart)" || { echo "FAIL: the CMP-style renders are equal or empty"; fail=1; }

  # 1. runtime set in identity.yaml (and none in the ConfigMap): the gate's tree is the CMP's, with the OpenTelemetry pod annotations
  runreal real-runtime "${good}" ""
  c="$(change real-runtime)"
  expect "real chart, runtime from identity.yaml: render and ingest exit 0" "$(cat "$d/real-runtime/render.rc")$(cat "$d/real-runtime/ingest.rc")" 00
  expect "real chart, runtime from identity.yaml: the gate's tree equals the CMP-style render's" "$(jq -r .treeDigest "$c" 2>/dev/null)" "${want_java}"
  grep -q 'instrumentation.opentelemetry.io/inject-java: "obs-prod/hangar"' "$d/vol-real-runtime/rendered/hangar-prod__prod/head.yaml" \
    && echo "ok   real chart, runtime from identity.yaml: the Rollout carries the injection annotation" || { echo "FAIL: no injection annotation in the gate's render"; fail=1; }

  # 2. the broker's answer does not account for the cluster's observability (empty, or an older broker): fail closed, never a tree without it
  runreal real-empty '{"clusterDefaults":false,"clusterDefaultsError":"cluster-defaults.yaml does not parse"}' "java"
  expect "empty broker answer: the gate fails closed (the step exits 1)" "$(cat "$d/real-empty/ingest.rc")" 1
  expect "empty broker answer: no change is built, so none is registered" "$(ls "$(change real-empty)" 2>/dev/null | wc -l | tr -d ' ')" 0
  grep -q 'does not account for its observability facts' "$d/real-empty/render.log" && echo "ok   empty broker answer: the log names the cause" || { echo "FAIL empty broker answer: cause not in the log"; fail=1; }
  # a broker older than glidepath#319 (no clusterDefaults): fails closed as too old, whatever the ConfigMap's runtime (no legacy fallback)
  old='{"observability":{"namespace":"obs-prod","instrumentation":"obs-prod/hangar"}}'
  runreal real-legacy "${old}" "java"
  expect "old broker, real chart: the gate fails closed and builds no change" "$(cat "$d/real-legacy/ingest.rc")$(ls "$(change real-legacy)" 2>/dev/null | wc -l | tr -d ' ')" 10
  grep -q 'the broker is too old' "$d/real-legacy/render.log" && echo "ok   old broker, real chart: the log says the broker is too old" || { echo "FAIL: old broker: 'too old' not in the render log"; fail=1; }
  grep -q 'legacy observability fallback' "$d/real-legacy/pick.log" && { echo "FAIL: old broker: the fetch log still takes the legacy fallback"; fail=1; } || echo "ok   old broker, real chart: no legacy fallback in the fetch log"
  runreal real-legacy-none "${old}" ""
  expect "old broker with no ConfigMap runtime: also fails closed" "$(cat "$d/real-legacy-none/ingest.rc")$(ls "$(change real-legacy-none)" 2>/dev/null | wc -l | tr -d ' ')" 10
  runreal real-otherenv '{"clusterDefaults":true,"observability":{"namespace":"obs-prod","instrumentation":"obs-prod/hangar"},"identity":{"runtimes":{"staging":"java"},"charts":{}}}' "java"
  expect "identity.yaml only for another environment: the gate fails closed" "$(cat "$d/real-otherenv/ingest.rc")$(ls "$(change real-otherenv)" 2>/dev/null | wc -l | tr -d ' ')" 10
  runreal real-nodefaults '{"clusterDefaults":false,"identity":{"runtimes":{"prod":"java"},"charts":{}}}' "java"
  expect "clusterDefaults:false: the gate fails closed, not the older-broker fallback" "$(cat "$d/real-nodefaults/ingest.rc")$(ls "$(change real-nodefaults)" 2>/dev/null | wc -l | tr -d ' ')" 10
  runreal real-noid '{"clusterDefaults":true,"observability":{"namespace":"obs-prod","instrumentation":"obs-prod/hangar"}}' "java"
  expect "no identity.yaml facts for a cluster: the gate fails closed" "$(cat "$d/real-noid/ingest.rc")$(ls "$(change real-noid)" 2>/dev/null | wc -l | tr -d ' ')" 10

  # 3. the ConfigMap says python, identity.yaml says java: identity.yaml wins
  runreal real-cm-differs "${good}" "python"
  c="$(change real-cm-differs)"
  expect "ConfigMap runtime differs from identity.yaml: the gate's tree is the identity.yaml (java) one" "$(jq -r .treeDigest "$c" 2>/dev/null)" "${want_java}"
  expect "ConfigMap runtime differs from identity.yaml: the injected runtime is java" "$(yq -r .observability.runtime "$d/real-cm-differs/rtmp/scratch/injected.hangar-prod.prod.yaml")" java

  # 4. the register step logs what the registration was rendered from
  w="$d/real-runtime/w"; st=register
  i="$(yq ".spec.steps | to_entries | .[] | select(.value.name == \"${st}\") | .key" "$d/task.yaml")"
  yq ".spec.steps[${i}].script" "$d/task.yaml" | sed -e "s#/work#$w#g" -e "s#\$(results.outcome.path)#$w/r.outcome#g" \
    -e "s#\$(results.findings-summary.path)#$w/r.summary#g" -e "s#\$(results.change-ids.path)#$w/r.ids#g" \
    -e "s#/var/run/secrets/clearance#$w#g" > "$w/${st}.sh"
  printf '#!/usr/bin/env bash\nprintf "{}\\n500"\n' > "$d/bin/curl"; chmod +x "$d/bin/curl"; echo tok > "$w/clearance-token"
  ( cd "$w" && PATH="$d/bin:$PATH" APP_NAME=gate-api CLEARANCE_URL=http://clearance.test TOWER_URL= PIPELINE_RUN=pr1 REPO_URL=https://github.com/o/gitops-gate-api NAMESPACE=x bash "$w/${st}.sh" ) > "$w/${st}.log" 2>&1
  grep -q "render inputs: .*\"runtime\":\"java\".*\"runtimeSource\":\"identity.yaml\"" "$w/${st}.log" && echo "ok   register logs the render inputs" || { echo "FAIL register: no render inputs in its log"; cat "$w/${st}.log"; fail=1; }
  expect "register logs every object's digest" "$(grep -cE '^  [0-9a-f]{64} (unchanged|added|changed) ' "$w/${st}.log")" "$(jq '.objects | length' "$(change real-runtime)")"
  grep -q "tree ${want_java}" "$w/${st}.log" && echo "ok   register logs the tree" || { echo "FAIL register: tree not logged"; fail=1; }
  grep -q 'legacyFallback\|legacy observability fallback' "$w/${st}.log" && { echo "FAIL register: the log still mentions the legacy fallback"; fail=1; } || echo "ok   register log carries no legacy fallback"
  # a chart pin that differs is a WARNING in the register log
  w="$d/real-runtime/w"; jq '.chartParity = "differs" | .applicationChart = {targetRevision: "v0.0.1"}' "$w/observability/hangar-prod__prod.inputs.json" > "$w/x.json" && mv "$w/x.json" "$w/observability/hangar-prod__prod.inputs.json"
  ( cd "$w" && PATH="$d/bin:$PATH" APP_NAME=gate-api CLEARANCE_URL=http://clearance.test TOWER_URL= PIPELINE_RUN=pr1 REPO_URL=https://github.com/o/gitops-gate-api NAMESPACE=x bash "$w/register.sh" ) > "$w/register2.log" 2>&1
  grep -q "WARNING: the Application pins a chart other than the one cicd.yaml names" "$w/register2.log" && echo "ok   register warns on a chart-pin mismatch" || { echo "FAIL register: no chart-pin warning"; fail=1; }
  rm -f "$d/bin/curl"
fi

# The ConfigMap the render reads: the cluster name and runtime always, this cluster's block (glidepath-app's own
# observabilityValues, what the ApplicationSets inject) only when the cluster sets any.
app=(helm template t charts/glidepath-app --set devClusterName=d --set build.x=1 --set platformIdentity.appName=a --set platformIdentity.runtime=python
     --set defaultChart.repoURL=https://x --set defaultChart.targetRevision=v1 --show-only templates/identity/observability-values.yaml)
expect "glidepath-app writes the observability ConfigMap" \
  "$("${app[@]}" --set observability.namespace=obs --set observability.instrumentation=otel/x | yq '.data | [.cluster, .runtime] | join(",")')" "d,python"
expect "with the block" \
  "$("${app[@]}" --set observability.namespace=obs --set observability.instrumentation=otel/x | yq '.data."values.yaml"' | yq -o=json -I0 .)" \
  '{"observability":{"namespace":"obs","instrumentation":"otel/x","runtime":"python"}}'
expect "and without it when the cluster sets none" "$("${app[@]}" | yq '.data | has("values.yaml")')" false

# A new environment (no base tree) lists every object as added.
run newenv
rm -rf "$d/newenv/base/hangar-prod"; mkdir -p "$d/newenv/base"; rm -f "$d/newenv"/helm-*.args
pipe newenv
expect "new environment: all added" "$(jq -r '[.objects[].op] | unique | join(",")' "$(change newenv)")" added

# An `unattested` provenance verdict (an AI co-author trailer outside Clearance) is a person's change, not `unknown`.
run unattested
w="$d/unattested"
jq '.provenance = {identity: {status: "unattested"}, scope: {status: "unattested"}} | .looksAgent = false' "$w/meta.json" > "$w/meta2.json" && mv "$w/meta2.json" "$w/meta.json"
rm -f "$w"/helm-*.args
pipe unattested
expect "unattested: the proposer is a person" "$(jq -r '[.proposerKind, .proposer, (.agent // "none"), .checks.provenance] | join(",")' "$(change unattested)")" "person,user:dana,none,unattested"
run unknown-prov
w="$d/unknown-prov"
jq '.provenance = {identity: {status: "unrecorded"}} | .looksAgent = true' "$w/meta.json" > "$w/meta2.json" && mv "$w/meta2.json" "$w/meta.json"
pipe unknown-prov
expect "an unrecorded agent PR stays unknown" "$(jq -r .proposerKind "$(change unknown-prov)")" unknown

# render-only (the advisory copy's companion): a render failure fails the step; a good render skips every later step.
run ro-ok
w="$d/ro-ok"
pipe ro-ok RENDER_ONLY=true
expect "render-only: a good render exits 0" "$(cat "$w/ingest.rc")" 0
[[ -f "$w/w/skip-rest" ]] && echo "ok   render-only: later steps are skipped" || { echo "FAIL render-only: no skip marker"; fail=1; }
run ro-bad
w="$d/ro-bad"; touch "$w/observability/hangar-prod__prod.yaml.unreadable"
pipe ro-bad RENDER_ONLY=true
rc="$(cat "$w/ingest.rc")"
[[ "${rc}" != 0 && ! -f "$w/w/skip-rest" ]] && echo "ok   render-only: a render failure fails the step (exit ${rc})" || { echo "FAIL render-only: rc=${rc}"; fail=1; }
for step in admission register report; do
  i="$(yq ".spec.steps | to_entries | .[] | select(.value.name == \"${step}\") | .key" "$d/task.yaml")"
  yq ".spec.steps[${i}].script" "$d/task.yaml" | grep -q 'skip-rest' || { echo "FAIL: step ${step} ignores the render-only marker"; fail=1; }
done
# The fetch phase ends at publish: the ingest step marks every later step to skip, and does nothing else.
w="$d/ro-ok"; rm -rf "$w/wf"; mkdir -p "$w/wf"
sstep "$d/task.yaml" ingest | loc "$w/wf" x x x x > "$w/ingest-fetch.sh"
( cd "$w/wf" && env PHASE=fetch PIPELINE_RUN=run-1 bash "$w/ingest-fetch.sh" ) > /dev/null 2>&1
[[ -f "$w/wf/skip-rest" && ! -d "$w/wf/eval" ]] && echo "ok   fetch phase: ingest skips the rest and reads nothing" || { echo "FAIL fetch phase"; fail=1; }

# A plan line whose 4th column is false is never rendered or registered, and a REQUIRED check must still pass for it: render
# skips it (no helm call), register writes outcome `skipped`, report exits 0. The fetch step writes false only on a cluster
# with no Clearance, for an environment cicd.yaml does not mark production: true (files/lib/protection.sh; with a Clearance
# every environment is registered and Clearance decides, tests/clearance_gate_protection_test.sh).
run unprot
w="$d/unprot"; rm -f "$w"/helm-*.args
echo "hangar-staging|staging|default|false|default" > "$w/plan.txt"
pipe unprot
expect "unprotected: render and ingest exit 0" "$(cat "$w/render.rc")$(cat "$w/ingest.rc")" 00
expect "unprotected: marked skipped" "$(cat "$w/w/eval/hangar-staging__staging/status")" skipped
expect "unprotected: nothing was rendered" "$(ls "$w"/helm-*.args 2>/dev/null | wc -l | tr -d ' ')" 0
w="$d/unprot/w"
for st in register report; do
  i="$(yq ".spec.steps | to_entries | .[] | select(.value.name == \"${st}\") | .key" "$d/task.yaml")"
  yq ".spec.steps[${i}].script" "$d/task.yaml" | sed -e "s#/work#$w#g" -e "s#\$(results.outcome.path)#$w/r.outcome#g" \
    -e "s#\$(results.findings-summary.path)#$w/r.summary#g" -e "s#\$(results.change-ids.path)#$w/r.ids#g" \
    -e "s#/var/run/secrets/clearance#$w#g" > "$w/${st}.sh"
  ( cd "$w" && PATH="$d/bin:$PATH" APP_NAME=gate-api CLEARANCE_URL= TOWER_URL= PIPELINE_RUN=pr1 REPO_URL=https://github.com/o/gitops-gate-api NAMESPACE=x bash "$w/${st}.sh" ) > "$w/${st}.log" 2>&1
  expect "unprotected: ${st} exits 0 (a required check passes)" "$?" 0
done
expect "unprotected: outcome is skipped" "$(cat "$w/r.outcome")" skipped

# The Pipeline: fetch and render first (never ignored), then register; the advisory copy gets a hard render-check after it.
pl() { helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml "$@" --show-only templates/pipelines/clearance-gate-check.yaml; }
adv="$(pl | yq '[.spec.tasks[] | .name + ((.onError // "") | select(. != "") | ":" + .)] | join(" ")')"
expect "advisory pipeline: fetch, render (neither ignored), register-advisory (ignored), a render-check (not ignored) and not-applicable (CG-3)" "${adv}" "fetch render register-advisory:continue render-check not-applicable"
printf 'releaseGuardrailOverrides:\n  clearance-gate: { required: true }\n' > "$d/req.yaml"
req="$(pl -f "$d/req.yaml" | yq '[.spec.tasks[] | .name] | join(" ")')"
expect "required pipeline: fetch, render, one hard register task and not-applicable (CG-3)" "${req}" "fetch render register not-applicable"

[[ "${fail}" == 0 ]] && echo "PASS clearance_gate_parity_test" || { echo "FAILED (KEEP=1 keeps ${d})"; exit 1; }
