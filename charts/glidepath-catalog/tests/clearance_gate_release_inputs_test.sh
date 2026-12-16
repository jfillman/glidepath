#!/usr/bin/env bash
# W-25 PR 2: the clearance gate's join also carries the render inputs of the HEAD side (chart coordinates with the resolved commit, the
# observability block, serviceNamespacePattern), and join-release writes them to the release record next to clearanceId and clearanceTree.
# Runs the real register step of clearance-gate.yaml and the real step of join-release.yaml against a stub curl and kubectl:
#   1. one environment: the inputs and the time the gate read the PR travel in the joins result and reach the record, as compact JSON
#   2. the result budget: the four results of the register step fit RESULT_BUDGET whatever the number of environments; equal inputs are
#      shared, then the inputs of the last environments are dropped, and clearanceId/clearanceTree are not lost for it
#   3. hostile values in a join (injection, extra keys, bad shapes, oversize, forward references): nothing of them is written or printed,
#      and a bad input never costs the join itself
#   4. reruns: of two runs of one release, the one that read the PR last stands; a release past `proposed` keeps its inputs; a rerun
#      without inputs clears the earlier run's; a lost race is retried
# CATALOG=<a chart directory> runs the same checks against another copy of the catalog (the old code, to see them fail).
# Needs helm, python3 (pyyaml) and jq. Usage: charts/glidepath-catalog/tests/clearance_gate_release_inputs_test.sh
set -u
cd "$(dirname "$0")/../../.."
CATALOG="${CATALOG:-charts/glidepath-catalog}"
PROTECTION_LIB="$(cat charts/glidepath-catalog/files/lib/protection.sh)"; export PROTECTION_LIB
fail=0
d="$(mktemp -d)"
trap '[[ -n "${KEEP:-}" ]] || rm -rf "$d"' EXIT
step() { # <template> <step name> -> the step's script
  helm template t "${CATALOG}" -f charts/glidepath-catalog/tests/values.example.yaml --show-only "templates/tasks/$1.yaml" \
    | python3 -c "import sys,yaml; d=yaml.safe_load(sys.stdin.read()); print([s for s in d['spec']['steps'] if s['name']=='$2'][0]['script'])"
}
expect() { # <name> <got> <want>
  if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fail=1; fi
}
step clearance-gate register \
  | sed -e "s|/work|$d/w|g" -e "s|\$(results.outcome.path)|$d/outcome|" -e "s|\$(results.findings-summary.path)|$d/summary|" \
        -e "s|\$(results.change-ids.path)|$d/ids|" -e "s|\$(results.joins.path)|$d/joins|" -e "s|/var/run/secrets/clearance|$d/secret|" > "$d/register.sh"
step join-release join | sed -e "s|\$(results.joined.path)|$d/joined|" -e "s|\$(params.joins)|JOINS_PARAM|" > "$d/join.sh"
[[ -s "$d/join.sh" && -s "$d/register.sh" ]] || { echo "FAIL: a step did not render"; exit 1; }
mkdir -p "$d/secret" "$d/bin"; echo tok > "$d/secret/clearance-token"
cat > "$d/bin/curl" <<'STUB'
#!/usr/bin/env bash
# Clearance: the change id is made from the environment, the tree digest is the one sent
while (( $# )); do [[ "$1" == --data ]] && { f="${2#@}"; break; }; shift; done
printf '%s\n200' "$(jq -c '{id: ("chg_" + .env + "00000000000000000000"), state: "cleared", tier: 1, tree_digest: .treeDigest, reasons: [], requirement: null, approvals: [], cleared_by: "policy", deny_reason: null, expires_at: "2026-12-30T00:00:00Z"}' "${f}")"
STUB
cat > "$d/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  get) if [[ "$*" == *"-l "* ]]; then printf '%s' "${RECORDS}"; fi ;;
  patch)
    n=$(( $(cat "${PATCHCOUNT}" 2>/dev/null || echo 0) + 1 )); echo "${n}" > "${PATCHCOUNT}"
    printf '%s %s\n' "$3" "$(jq -c . <<<"${*: -1}")" >> "${PATCHLOG}"
    (( n > ${PATCH_FAILS:-0} )) ;;
esac
STUB
chmod +x "$d/bin/"*

SHA="0123456789abcdef0123456789abcdef01234567"
inputs() { # <cluster> <env> <chart revision> <commit> <runtime> [at]: what the fetch step leaves as <cluster>__<env>.inputs.json
  jq -nc --arg c "$1" --arg e "$2" --arg rev "$3" --arg sha "$4" --arg rt "$5" --arg at "${6:-2026-12-15T10:00:00Z}" \
    '{cluster: $c, env: $e, releaseInputs: {at: $at, chart: {repoURL: "https://example.test/o/airframe", path: "charts/airframe-application", targetRevision: $rev, resolvedCommit: $sha},
      serviceNamespacePattern: "{type}-{app}-{env}", observability: {namespace: "observability", instrumentation: "observability/auto", runtime: $rt}}}'
}
layout() { # <scenario inputs: cluster env inputs-json ...>: the registered environments, from the fetch step's output
  rm -rf "$d/w"; mkdir -p "$d/w/eval" "$d/w/observability"
  echo plan > "$d/w/plan.txt"
  echo '{"ci":"pass","total":0,"open":[],"failed":[],"wait":{"outcome":"complete"}}' > "$d/w/checks-detail.json"
  while (( $# )); do
    local c="$1" e="$2" in="$3"; shift 3
    mkdir -p "$d/w/eval/${c}-${e}"
    jq -nc --arg c "${c}" --arg e "${e}" --arg t "sha256:$(printf '%s' "${c}${e}" | shasum -a 256 | cut -c1-64)" '{cluster: $c, env: $e, pr: 7, treeDigest: $t}' > "$d/w/eval/${c}-${e}/change.json"
    [[ -z "${in}" ]] || printf '%s\n' "${in}" > "$d/w/observability/${c}__${e}.inputs.json"
  done
}
register() { # [VAR=value ...]
  rm -f "$d/joins" "$d/outcome" "$d/summary" "$d/ids"
  env PATH="$d/bin:${PATH}" APP_NAME=shop CLEARANCE_URL=http://clearance TOWER_URL= PIPELINE_RUN= REPO_URL=https://github.com/o/gitops-shop.git \
    PR_NUMBER=7 NAMESPACE=app-shop-cicd "$@" bash "$d/register.sh" > "$d/register.out" 2>&1 || { echo "FAIL: register exited non-zero"; cat "$d/register.out"; fail=1; }
}
join() { # <records JSON> <joins JSON> [VAR=value ...] -> the patch log (join-release's stdout and stderr are in $d/join.out)
  local records="$1" joins="$2"; shift 2
  PATCHLOG="$d/patch.log"; PATCHCOUNT="$d/patch.count"; : > "${PATCHLOG}"; rm -f "${PATCHCOUNT}"; export PATCHLOG PATCHCOUNT
  env PATH="$d/bin:${PATH}" RECORDS="${records}" REPO_URL=https://github.com/o/gitops-shop.git JOINS="${joins}" NAMESPACE=app-shop-cicd "$@" \
    bash "$d/join.sh" > "$d/join.out" 2>&1 || { echo "FAIL: join-release exited non-zero"; cat "$d/join.out"; fail=1; }
  cat "${PATCHLOG}"
}
records() { # <state> [extra data JSON] -> one record of PR 7 (cluster hangar-prod, env prod)
  local x="${2:-}"; [[ -n "${x}" ]] || x='{}'
  jq -nc --arg s "$1" --argjson x "${x}" '{items: [{metadata: {name: "release-tracking-c7", resourceVersion: "41"}, data: ({prUrl: "https://github.com/o/gitops-shop/pull/7", state: $s} + $x)}]}'
}
data() { jq -c '.data' <<<"$1"; }   # the data part of a logged patch line "<name> <patch>"
patch_of() { sed 's/^[^ ]* //' <<<"$1"; }
results_size() { # the four results as Tekton serialises them, plus its own entries (160), as the register step counts them
  python3 - "$d" <<'PY'
import json, sys
d = sys.argv[1]
r = lambda n: open("%s/%s" % (d, n), encoding="utf-8").read()
msg = json.dumps([{"key": k, "value": r(f), "type": 1} for k, f in (("change-ids", "ids"), ("joins", "joins"), ("outcome", "outcome"), ("findings-summary", "summary"))], separators=(",", ":"), ensure_ascii=False)
print(len(msg.encode("utf-8")) + 160)
PY
}

# ---- 1. one environment: the inputs reach the record ----
layout hangar-prod prod "$(inputs hangar-prod prod v0.3.180 "${SHA}" java)"
register
expect "1. the joins result carries the inputs and when the PR was read" \
  "$(jq -c '.[0] | [.cluster, .env, (.in.chart.resolvedCommit == "'"${SHA}"'"), .in.at, .in.serviceNamespacePattern, .in.observability.runtime]' "$d/joins")" \
  '["hangar-prod","prod",true,"2026-12-15T10:00:00Z","{type}-{app}-{env}","java"]'
out="$(join "$(records proposed)" "$(cat "$d/joins")")"
expect "1. one patch, on this PR's record, with the resource version as the precondition" "$(wc -l <<<"${out}" | tr -d ' ') $(jq -r '.metadata.resourceVersion' <<<"$(patch_of "${out}")")" "1 41"
expect "1. renderInputs is the compact JSON of the inputs, as one string" \
  "$(jq -r '.data.renderInputs' <<<"$(patch_of "${out}")" | jq -c '[.chart.repoURL, .chart.path, .chart.targetRevision, .chart.resolvedCommit, .serviceNamespacePattern, .observability.namespace]')" \
  '["https://example.test/o/airframe","charts/airframe-application","v0.3.180","'"${SHA}"'","{type}-{app}-{env}","observability"]'
expect "1. joinedAt is when the gate read the PR; clearanceId and clearanceTree are still written" \
  "$(jq -c '.data | [.joinedAt, .clearanceId, (.clearanceTree | startswith("sha256:"))]' <<<"$(patch_of "${out}")")" '["2026-12-15T10:00:00Z","chg_prod00000000000000000000",true]'
expect "1. the record is found by the PR, and the run's result names it" "$(cat "$d/joined")" release-tracking-c7

# no inputs recorded (an unreadable environment never registers, but a fetch older than this change leaves none): the join is as before
layout hangar-prod prod ""
register
expect "1. no inputs file: the join has no in and no at" "$(jq -c '.[0] | keys' "$d/joins")" '["cluster","env","id","pr","tree"]'
out="$(join "$(records proposed)" "$(cat "$d/joins")")"
expect "1. ... and the patch writes the join, and no render inputs" "$(jq -c '.data | keys' <<<"$(patch_of "${out}")")" '["clearanceId","clearanceTree","renderInputs"]'
expect "1. ... renderInputs is null in it (a merge patch removes the key)" "$(jq -c '.data.renderInputs' <<<"$(patch_of "${out}")")" null

# ---- 2. the result budget ----
layout hangar-prod dev "$(inputs hangar-prod dev v0.3.180 "${SHA}" java)" hangar-prod stage "$(inputs hangar-prod stage v0.3.180 "${SHA}" java)" \
  hangar-prod prod "$(inputs hangar-prod prod v0.3.180 "${SHA}" java)"
register
expect "2. three environments with equal inputs: each row has them, the equal ones as a reference to the first" \
  "$(jq -c '[.[] | (.in | if type == "object" then "inputs" else . end)]' "$d/joins")" '["inputs","=0","=0"]'
expect "2. ... and the four results fit the budget" "$([[ "$(results_size)" -le 2048 ]] && echo yes)" yes
recs="$(jq -nc '{items: [range(0; 3) as $i | {metadata: {name: "release-tracking-r\($i)", resourceVersion: "1"}, data: {prUrl: "https://github.com/o/gitops-shop/pull/7", state: "proposed"}}]}')"
join "$(jq -c '.items = [.items[0]]' <<<"${recs}")" "$(cat "$d/joins")" > /dev/null
expect "2. the reference is resolved by join-release: every row that was written got the inputs" "$(grep -c "render inputs" "$d/join.out")" 3 2>/dev/null

# many environments, each with inputs of its own (the worst case): the budget holds, no join loses its id or tree to the inputs
args=(); for i in $(seq 1 12); do args+=(hangar-prod "e$i" "$(inputs hangar-prod "e$i" "v0.3.$i" "$(printf '%040x' "$i")" "rt$i")"); done
layout "${args[@]}"
register RESULT_BUDGET=4096
n="$(jq 'length' "$d/joins")"; with_in="$(jq '[.[] | select(has("in"))] | length' "$d/joins")"
expect "2. 12 environments with inputs of their own: the four results fit the budget" "$([[ "$(results_size)" -le 4096 ]] && echo yes)" yes
expect "2. ... every row kept has its change id and tree digest" "$(jq '[.[] | select((.id // "") != "" and (.tree // "") != "")] | length' "$d/joins")" "${n}"
expect "2. ... the inputs went first: more rows kept than rows with inputs, and the first row has them" "$([[ "${n}" -gt "${with_in}" && "$(jq '.[0] | has("in")' "$d/joins")" == true ]] && echo yes)" yes
expect "2. ... the inputs are dropped from the last rows, never from the middle" \
  "$(jq -c '[.[] | has("in")] | . as $a | [range(0; length)] | all(. as $i | (($a[$i]) or (($a[$i:] | any) | not)))' "$d/joins")" true
grep -q "keep their join (clearanceId, clearanceTree) without the render inputs" "$d/register.out" && echo "ok   2. ... and the log says so" || { echo "FAIL 2. the dropped inputs are not reported"; fail=1; }
expect "2. the gate's outcome and summary are still written" "$(cat "$d/outcome")/$([[ -s "$d/summary" ]] && echo yes)" "cleared/yes"
expect "2. the ids result lists every registered change" "$(tr ',' '\n' < "$d/ids" | grep -c .)" 12

# the default budget, the same twelve: the ids and trees alone do not fit, so the rows are cut (as before this change), and the gate still passes
register
expect "2. at the default budget the results fit it, and the gate's outcome is intact" "$([[ "$(results_size)" -le 2048 ]] && echo yes)/$(cat "$d/outcome")" "yes/cleared"
expect "2. ... and the rows that were cut are reported" "$(grep -c 'do not fit the results of this step' "$d/register.out")" 1

# twenty environments, a budget that holds the lot: nothing is dropped; and the default budget holds what it holds, with the summary cut to fit
args=(); for i in $(seq 1 20); do args+=(hangar-prod "e$i" "$(inputs hangar-prod "e$i" v0.3.180 "${SHA}" java)"); done
layout "${args[@]}"
register RESULT_BUDGET=16384
expect "2. a budget that holds twenty environments with equal inputs: all twenty, all with inputs" "$(jq '[.[] | has("in")] | all' "$d/joins") $(jq length "$d/joins")" "true 20"
register RESULT_BUDGET=1024
expect "2. a small budget: the results still fit it" "$([[ "$(results_size)" -le 1024 ]] && echo yes)" yes
expect "2. ... and the outcome is intact" "$(cat "$d/outcome")" cleared

# sixty environments: the ids alone are past the budget; they are cut and reported, the comment still lists every one, and joins outlive ids
args=(); for i in $(seq 1 60); do args+=(hangar-prod "e$i" ""); done
layout "${args[@]}"
register
expect "2. sixty ids: the results fit the budget, and the outcome is intact" "$([[ "$(results_size)" -le 2048 ]] && echo yes)/$(cat "$d/outcome")" "yes/cleared"
expect "2. ... the ids left out are reported" "$(grep -c 'do not fit the change-ids result' "$d/register.out")" 1
expect "2. ... joins are kept rather than ids" "$([[ "$(jq length "$d/joins")" -gt 0 ]] && echo yes)" yes
expect "2. ... and the comment lists all sixty" "$(grep 'Clearance ids:' "$d/w/report.md" | grep -oE 'chg_[A-Za-z0-9]+' | wc -l | tr -d ' ')" 60

# ---- 3. hostile values in a join (join-release's own input, whatever the register step sent) ----
good_in="$(jq -c '.releaseInputs' <<<"$(inputs hangar-prod prod v0.3.180 "${SHA}" java)")"
rowat() { # <time>: a valid row whose inputs say the gate read the PR at that time
  jq -c --arg at "$1" '.[0].in.at = $at' <<<"$(row '{}')"
}
row() { # <JSON merged over a valid row>
  jq -nc --argjson over "$1" --argjson in "${good_in}" '[{cluster: "hangar-prod", env: "prod", id: "chg_1", tree: "sha256:abc", pr: "7", in: $in} + $over]'
}
bad_in() { # <jq filter over the valid inputs> <name>: the join is written, the inputs are not, and nothing of the value is printed
  local out; out="$(join "$(records proposed)" "$(row "$(jq -nc --argjson in "${good_in}" "{in: (\$in | $1)}")")")"
  expect "3. $2: the join is still written" "$(jq -c '.data | [.clearanceId, .renderInputs]' <<<"$(patch_of "${out}")")" '["chg_1",null]'
  grep -q "not of the expected shape" "$d/join.out" && echo "ok   3. $2: refused, and said so" || { echo "FAIL 3. $2: no refusal in the log"; fail=1; }
}
bad_in '.evil = 1' "an extra key"
bad_in '.at = "yesterday"' "a time that is not a time"
bad_in '.at = "2026-12-15 10:00:00"' "a time in another form"
bad_in '.at = 5' "a time that is a number"
bad_in '.chart.evil = "x"' "an extra chart key"
bad_in '.chart.repoURL = "file:///etc"' "a repoURL that is not https or oci"
bad_in '.chart.repoURL = "https://example.test/o/r;touch pwned"' "a repoURL with shell characters"
bad_in '.chart.repoURL = "https://u:p@example.test/o/r"' "a repoURL with credentials"
bad_in '.chart.targetRevision = "../x"' "a revision that leaves its place"
bad_in '.chart.targetRevision = "main\nx"' "a revision with a newline"
bad_in '.chart.path = "/etc"' "an absolute path"
bad_in '.chart.path = "a/../../b"' "a path with .."
bad_in '.chart.resolvedCommit = "zzzz"' "a commit that is not hex"
bad_in '.chart.resolvedCommit = 7' "a commit that is a number"
bad_in '.chart = "x"' "a chart that is not an object"
bad_in 'del(.chart)' "no chart"
bad_in '.observability.runtime = "a\nb"' "an observability value with a newline"
bad_in '.observability.runtime = "a\" ,\"clearanceId\":\"x"' "an observability value that tries to close the string"
bad_in '.observability.extra = "x"' "an extra observability key"
bad_in '.observability.runtime = 3' "an observability value that is a number"
bad_in '.serviceNamespacePattern = "x\"y"' "a pattern with a quote"
bad_in '.serviceNamespacePattern = ""' "an empty pattern"
bad_in '.chart.path = ("a" * 1600)' "inputs past the size bound"
# a reference that does not point to an earlier row's inputs
out="$(join "$(records proposed)" '[{"cluster":"hangar-prod","env":"prod","id":"chg_1","tree":"sha256:abc","pr":"7","in":"=0"}]')"
expect "3. a reference to itself: the join is written without inputs" "$(jq -c '.data | [.clearanceId, .renderInputs]' <<<"$(patch_of "${out}")")" '["chg_1",null]'
out="$(join "$(records proposed)" '[{"cluster":"hangar-prod","env":"prod","id":"chg_1","tree":"sha256:abc","pr":"7","in":"=5"}]')"
expect "3. a forward reference: the same" "$(jq -c '.data | [.clearanceId, .renderInputs]' <<<"$(patch_of "${out}")")" '["chg_1",null]'
out="$(join "$(records proposed)" '[{"cluster":"hangar-prod","env":"prod","id":"chg_1","tree":"sha256:abc","pr":"7"},{"cluster":"hangar-prod","env":"prod","id":"chg_2","tree":"sha256:abd","pr":"7","in":"=0"}]')"
expect "3. a reference to a row with no inputs: no inputs" "$(jq -c '[.data.renderInputs]' <<<"$(patch_of "$(tail -1 <<<"${out}")")")" '[null]'
out="$(join "$(records proposed)" '[{"cluster":"hangar-prod","env":"prod","id":"chg_1","tree":"sha256:abc","pr":"7","in":"==0"}]')"
expect "3. a reference in another form: the same" "$(jq -c '.data.renderInputs' <<<"$(patch_of "${out}")")" null

# values of the join itself that are not of the expected shape: nothing is written, the gate is not failed, and the value is never printed
for bad in '{"id":"chg_1\",\"clearanceTree\":\"x"}' '{"id":"$(touch pwned)"}' '{"id":"a b"}' '{"id":"chg\n1"}' '{"tree":"sha256:abc\nx"}' '{"tree":"a`b`"}' \
           '{"cluster":"x y"}' '{"cluster":"A"}' '{"env":"../x"}' '{"id":7}' '{"id":{"a":1}}' '{"id":["a"]}'; do
  out="$(join "$(records proposed)" "$(row "${bad}")")"
  expect "3. a join with ${bad}: nothing written" "${out}" ""
  [[ ! -e pwned && ! -e "$d/pwned" ]] || { echo "FAIL 3. a value was executed"; fail=1; rm -f pwned; }
  if grep -qE 'touch pwned|clearanceTree' "$d/join.out"; then echo "FAIL 3. a refused value was printed: $(cat "$d/join.out")"; fail=1; fi
done
# a patch is always valid JSON, with the values only where they belong
out="$(join "$(records proposed)" "$(row '{"id":"chg_a.b:c-d","tree":"sha256:0a"}')")"
expect "3. the patch is valid JSON and its keys are the known ones" "$(jq -c '.data | keys' <<<"$(patch_of "${out}")")" '["clearanceId","clearanceTree","joinedAt","renderInputs"]'
expect "3. ... and the record's own fields are not in it" "$(jq -c '.data | has("prUrl") or has("state") or has("releaseId")' <<<"$(patch_of "${out}")")" false
# something that is not an array, and rows that are not objects
out="$(join "$(records proposed)" '{"a":1}')"; expect "3. joins that is an object: nothing written" "${out}" ""
out="$(join "$(records proposed)" '[1,"x",null,[2]]')"; expect "3. joins whose rows are not objects: nothing written" "${out}" ""

# ---- 4. reruns, races, and a release past proposed ----
out="$(join "$(records proposed '{"joinedAt":"2026-12-15T12:00:00Z","renderInputs":"{\"chart\":{}}"}')" "$(rowat 2026-12-15T10:00:00Z)")"
expect "4. an older run finishing after a newer one does not overwrite it (nothing is patched)" "${out}" ""
grep -q "later gate run" "$d/join.out" && echo "ok   4. ... and says so" || { echo "FAIL 4. no message for the skipped join"; fail=1; }
expect "4. ... and the release is not listed as joined" "$(cat "$d/joined")" ""
out="$(join "$(records proposed '{"joinedAt":"2026-12-15T09:00:00Z"}')" "$(rowat 2026-12-15T10:00:00Z)")"
expect "4. a newer run replaces an older one's" "$(jq -c '.data | [.joinedAt, .clearanceId]' <<<"$(patch_of "${out}")")" '["2026-12-15T10:00:00Z","chg_1"]'
out="$(join "$(records proposed '{"joinedAt":"2026-12-15T10:00:00Z"}')" "$(rowat 2026-12-15T10:00:00Z)")"
expect "4. the same run again (a retry of join-release) writes again" "$(jq -c '.data | .joinedAt' <<<"$(patch_of "${out}")")" '"2026-12-15T10:00:00Z"'
out="$(join "$(records proposed '{"joinedAt":"2026-12-15T12:00:00Z"}')" '[{"cluster":"hangar-prod","env":"prod","id":"chg_9","tree":"sha256:9","pr":"7"}]')"
expect "4. a join from a gate that sent no time is written as before" "$(jq -c '.data | [.clearanceId, (has("joinedAt"))]' <<<"$(patch_of "${out}")")" '["chg_9",false]'
out="$(join "$(records proposed '{"renderInputs":"{\"chart\":{}}","joinedAt":"2026-12-15T09:00:00Z"}')" '[{"cluster":"hangar-prod","env":"prod","id":"chg_2","tree":"sha256:2","pr":"7"}]')"
expect "4. a newer run with no inputs clears the earlier run's (they would not belong to the new tree)" "$(jq -c '.data.renderInputs' <<<"$(patch_of "${out}")")" null
for st in merged progressing healthy superseded; do
  out="$(join "$(records "${st}" '{"renderInputs":"{\"chart\":{}}","joinedAt":"2026-12-15T09:00:00Z"}')" "$(rowat 2026-12-15T10:00:00Z)")"
  expect "4. a release that is ${st}: the join is written, its inputs and their time are left as they are" "$(jq -c '.data | keys' <<<"$(patch_of "${out}")")" '["clearanceId","clearanceTree"]'
done
out="$(join "$(records proposed)" "$(row '{}')" PATCH_FAILS=2)"
expect "4. a patch that loses a race twice is retried, and lands" "$(wc -l <<<"${out}" | tr -d ' ') $(cat "$d/joined")" "3 release-tracking-c7"
out="$(join "$(records proposed)" "$(row '{}')" PATCH_FAILS=9)"
expect "4. a patch that never lands is three tries, a warning, and not a failed Task" "$(wc -l <<<"${out}" | tr -d ' ') $(grep -c 'could not write' "$d/join.out") [$(cat "$d/joined")]" "3 1 []"
# two environments of one PR are two records: each is ordered on its own
two='{"items":[{"metadata":{"name":"release-tracking-a","resourceVersion":"1","labels":{}},"data":{"prUrl":"https://github.com/o/gitops-shop/pull/7","state":"proposed","joinedAt":"2026-12-15T12:00:00Z"}}]}'
out="$(join "${two}" '[{"cluster":"hangar-prod","env":"prod","id":"chg_1","tree":"sha256:a","pr":"7"}]')"
expect "4. a join with no inputs (so no time) is not ordered against another: it is written" "$(jq -c '.data.clearanceId' <<<"$(patch_of "${out}")")" '"chg_1"'

[ $fail -eq 0 ] && echo "PASS clearance_gate_release_inputs_test" || exit 1
