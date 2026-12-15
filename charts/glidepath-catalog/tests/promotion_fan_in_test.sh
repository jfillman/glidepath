#!/usr/bin/env bash
# comment-pr-check-result.yaml's promotion-ready step (ADR-0029 phase 3), as rendered with promotion on. Runs the step's
# bash against a fake curl (GitHub + the broker) and kubectl (the release record) and checks when it asks for a
# promotion: only when every required gate is green on the PR's head commit, counting this gate's own verdict and the
# gate ledger (two gates finishing together), never twice for one attempt, never for a stale commit, a red gate, a
# merged PR or a PR without a release file. A green run past (or within a minute of) its tasks timeout is not taken as
# green: Tekton ends it timed out (2026-10-29). With releaseGuardrailOverridesByApp (2026-10-28) a gate advisory for one app
# (backstage: image-scan) does not hold that app's promotion, red or last, and still holds every other app's.
# With promotion.gateLedger.writer api (W-8) glidepath-api records the verdict: the step never patches, reads the others from the
# answer, and when the API does not answer decides from the check runs alone and exits 1.
# Needs helm, yq (mikefarah v4) and jq.
# Usage: charts/glidepath-catalog/tests/promotion_fan_in_test.sh
set -u
cd "$(dirname "$0")/../../.."
fail=0
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export SHA=1111111111111111111111111111111111111111
URL=https://github.com/jfillman/gitops-gate-api/pull/53

render_step() { # <out> [extra helm args...]
  local out="$1"; shift
  helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml \
    --set promotion.enabled=true --set promotion.pinDigest=true --set registries.flight.namespace=riley-roooo "$@" \
    --show-only templates/tasks/comment-pr-check-result.yaml > "$work/task.yaml" || exit 1
  yq '.spec.steps[] | select(.name == "promotion-ready") | .script' "$work/task.yaml" \
    | sed -e "s#/var/run/secrets/platform/broker-token#$work/broker-token#" -e "s#/var/run/secrets/platform/glidepath-api-token#$work/gv-token#" > "$work/$out"
  [[ -s "$work/$out" ]] || { echo "FAIL: no promotion-ready step rendered ($out)"; exit 1; }
}
# Every scenario runs against the per-app render (backstage: image-scan advisory); the gate-api ones are untouched by it.
render_step step.sh --set promotion.gateLedger.writer=direct --set-json 'releaseGuardrailOverridesByApp={"backstage":{"image-scan":{"required":false}}}'
cp "$work/task.yaml" "$work/task-direct.yaml"
render_step step-noapp.sh --set promotion.gateLedger.writer=direct
# C-7: Clearance's App reports the agent checks; nothing of Glidepath runs for them.
render_step step-clearance.sh --set promotion.gateLedger.writer=direct --set agentGates.clearanceUrl=http://clearance.example --set agentGates.clearanceChecks=true
# W-8: glidepath-api writes the gate ledger (promotion.gateLedger.writer api).
render_step step-api.sh --set promotion.gateLedger.writer=api
cp "$work/task.yaml" "$work/task-api.yaml"
helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml \
  --show-only templates/tasks/comment-pr-check-result.yaml | yq -e '.spec.steps[] | select(.name == "promotion-ready")' >/dev/null 2>&1 \
  && { echo "FAIL: promotion-ready renders with promotion off"; fail=1; }
# CG-4: the env that carries the matrix, its jq and glidepath-api's URL (not script text), one file each.
for n in GUARDRAIL_MATRIX APPLICABILITY_JQ CLASSIFICATION_API_URL; do
  yq -r ".spec.steps[] | select(.name == \"promotion-ready\") | .env[] | select(.name == \"$n\") | .value" "$work/task-direct.yaml" > "$work/env-$n"
  [[ -s "$work/env-$n" ]] || { echo "FAIL: the promotion-ready step has no $n"; exit 1; }
done
echo t > "$work/broker-token"
echo na-tok > "$work/na-token"
echo gv-tok > "$work/gv-token"

mkdir -p "$work/bin" "$work/lib"
echo 'github_app_installation_token() { echo gh-token; }' > "$work/lib/github-app.sh"
cat > "$work/bin/curl" <<'EOF'
#!/usr/bin/env bash
method=GET url="" data="" out="" fmt="" auth=""
while (( $# )); do
  case "$1" in
    -X) method="$2"; shift ;;
    -d) data="$2"; shift ;;
    -o) out="$2"; shift ;;
    -w) fmt="$2"; shift ;;
    -H) [[ "$2" == Authorization:* ]] && auth="$2"; shift ;;
    --max-time|--retry|--retry-max-time) shift ;;
    http*) url="$1" ;;
  esac
  shift
done
case "$method $url" in
  "POST http://glidepath-api"*/gate-verdict)
    # W-8: glidepath-api's answer (gv.json, HTTP gv-code, default 200); the call is recorded with its token.
    printf '%s %s %s\n' "$url" "$auth" "$data" >> "$FX/gv-calls"
    [[ ! -f "$FX/gv-down" ]] || exit 7
    cat "$FX/gv.json" > "${out:-/dev/stdout}" 2>/dev/null || echo '{}' > "${out:-/dev/stdout}"
    [[ -z "$fmt" ]] || printf '%s' "$(cat "$FX/gv-code" 2>/dev/null || echo 200)"
    exit 0 ;;
  "GET http://glidepath-api"*/classification*)
    # CG-4: glidepath-api's stored classification of the PR head (cls.json, HTTP cls-code, default 200 when it exists, else 404).
    printf '%s %s\n' "$url" "$auth" >> "$FX/cls-calls"
    [[ ! -f "$FX/cls-down" ]] || exit 7
    if [[ -f "$FX/cls.json" ]]; then cat "$FX/cls.json" > "${out:-/dev/stdout}"; [[ -z "$fmt" ]] || printf '200'
    else echo '{}' > "${out:-/dev/stdout}"; [[ -z "$fmt" ]] || printf '404'; fi
    exit 0 ;;
  "POST http://el-cdevents-broker"*) printf '%s\n' "$data" >> "$FX/events"; exit 0 ;;
  "GET "*/compare/*)
    # the merge base of the PR's base (main) and the head under test: any other pair is a request the scenario did not expect
    [[ ! -f "$FX/compare-fail" ]] || exit 22
    [[ "${url##*/compare/}" == "main...${SHA}" ]] || { echo "unexpected compare $url" >> "$FX/unexpected"; exit 22; }
    echo '{"merge_base_commit":{"sha":"basecommit","commit":{"tree":{"sha":"basetree"}}}}' ;;
  "GET "*/git/commits/*)
    # only the head under test (A) has a commit the scenario knows; B (the moved head) is known only to the PR route
    [[ "${url##*/}" == "$SHA" ]] || { echo "unexpected commit $url" >> "$FX/unexpected"; exit 22; }
    echo '{"tree":{"sha":"tree-of-'"${url##*/}"'"}}' ;;
  "GET "*/git/trees/*)
    # A's tree holds every path in files.json as a new blob; B's tree (files-b.json) is served only if a scenario defines it; the
    # base tree holds base-blobs.json (default: nothing). tree-truncated, tree-fail and tree-fail-base switch a read off.
    t="${url##*/trees/}"; t="${t%%\?*}"
    case "$t" in
      basetree) [[ ! -f "$FX/tree-fail-base" ]] || exit 22
        jq -c '{truncated: false, tree: [to_entries[] | {path: .key, type: "blob", sha: .value}]}' "$FX/base-blobs.json" 2>/dev/null || echo '{"truncated":false,"tree":[]}' ;;
      "tree-of-$SHA") [[ ! -f "$FX/tree-fail" ]] || exit 22
        jq -c --arg tr "$([[ -f "$FX/tree-truncated" ]] && echo true || echo false)" '{truncated: ($tr == "true"), tree: [.[] | {path: .filename, type: "blob", sha: "new"}]}' "$FX/files.json" ;;
      tree-of-*) echo "unexpected tree $url" >> "$FX/unexpected"
        [[ -f "$FX/files-b.json" ]] || exit 22
        jq -c '{truncated: false, tree: [.[] | {path: .filename, type: "blob", sha: "new"}]}' "$FX/files-b.json" ;;
      *) echo "unexpected tree $url" >> "$FX/unexpected"; exit 22 ;;
    esac ;;
  "GET "*/pulls/53)
    # pr-b.json: the PR's head has moved (A -> B): every read after the first one sees B
    if [[ -f "$FX/pr-b.json" && -f "$FX/pr-read" ]]; then cat "$FX/pr-b.json"; else touch "$FX/pr-read"; cat "$FX/pr.json"; fi ;;
  "POST "*/check-runs) printf '%s\n' "$data" >> "$FX/check-posts"; [[ ! -f "$FX/post-fail" ]] || exit 22; echo '{"id":99}' ;;
  "GET "*/check-runs*)
    # a check that lands later: the first read is checks.json, every read after it later.json
    src="$FX/checks.json"
    if [[ -f "$FX/later.json" && -f "$FX/served" ]]; then src="$FX/later.json"; else touch "$FX/served"; fi
    echo "$url" >> "$FX/check-urls"
    # GitHub's default listing (filter=latest) holds only the newest run per check name; filter=all holds every run.
    # checks.json is the full history, so a read that does not ask for filter=all gets the reduced listing.
    case "$url" in
      *filter=all*) [[ ! -f "$FX/fail-all" ]] || exit 22
        page="${url##*page=}"; [[ "$url" == *page=* ]] || page=1
        jq --argjson p "$page" '.check_runs |= .[(($p - 1) * 100):($p * 100)]' "$src" ;;
      *) jq '.check_runs |= (group_by(.name) | map(sort_by(.started_at) | last))' "$src" ;;
    esac ;;
  "GET "*/issues/53/comments*) cat "$FX/comments.json" 2>/dev/null || echo '[]' ;;
  "POST "*/issues/53/comments|"PATCH "*/issues/comments/*) printf '%s\n' "$data" >> "$FX/posted" ;;
  *) echo "unexpected $method $url" >&2; exit 22 ;;
esac
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$work/bin/sleep"
cat > "$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "get configmap"*) cat "$FX/records.json" ;;
  "get pipelinerun"*) [[ -f "$FX/pipelinerun.json" ]] && cat "$FX/pipelinerun.json" || { echo "not found" >&2; exit 1; } ;;
  "patch configmap"*)
    for a in "$@"; do [[ "$prev" == -p ]] && p="$a"; prev="$a"; done
    echo "$p" >> "$FX/patches"
    if [[ -f "$FX/conflict-once" ]]; then rm "$FX/conflict-once"; echo "Operation cannot be fulfilled: the object has been modified" >&2; exit 1; fi ;;
  *) echo "unexpected kubectl $*" >&2; exit 1 ;;
esac
EOF
printf '#!/usr/bin/env bash\nshasum -a 256 "$@"\n' > "$work/bin/sha256sum"
command -v sha256sum >/dev/null && rm "$work/bin/sha256sum"
chmod +x "$work/bin/"*

expect() { # <name> <got> <want>
  if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fail=1; fi
}
scenario() { # <name> [gate]: a promotable release PR whose required gates are green except this gate, still running
  FX="$work/fx-$1"; mkdir -p "$FX/gate"; export FX
  GATE="${2:-sbom}"
  echo success > "$FX/gate/verdict"; echo 53 > "$FX/gate/pr"
  jq -n --arg sha "$SHA" --arg u "$URL" '{state: "open", merged: false, html_url: $u, base: {ref: "main"}, head: {sha: $sha, ref: "release-prod-f54c3652"}}' > "$FX/pr.json"
  echo '[{"filename":"hangar-prod/prod/release.yaml"}]' > "$FX/files.json"
  jq -n --arg g "$GATE" '{check_runs: [ "sast","image-scan","provenance","sbom","values","itsm","policy-validation","agent-gates","qa"
          | {name: ("Pipelines as Code CI / " + . + "-"), status: (if . == $g then "in_progress" else "completed" end),
             conclusion: (if . == $g then null else "success" end), started_at: "2026-10-28T10:00:00Z"} ]}' > "$FX/checks.json"
  jq -n --arg u "$URL" '{items: [{metadata: {name: "release-tracking-other", resourceVersion: "7"}, data: {prUrl: "https://github.com/jfillman/gitops-gate-api/pull/1"}},
          {metadata: {name: "release-tracking-abc", resourceVersion: "41"}, data: {prUrl: $u}}]}' > "$FX/records.json"
}
run() {
  ( cd "$FX" && PATH="$work/bin:$PATH" PLATFORM_LIB="$work/lib" GATE_WORK="$FX/gate" GITHUB_TOKEN_BROKER_URL=x \
      CDEVENTS_BROKER_URL=http://el-cdevents-broker.platform-system.svc.cluster.local:8080 \
      GLIDEPATH_API_URL=http://glidepath-api.platform-system.svc.cluster.local:8080 \
      GUARDRAIL_MATRIX="$(cat "$work/env-GUARDRAIL_MATRIX")" APPLICABILITY_JQ="$(cat "$work/env-APPLICABILITY_JQ")" \
      CLASSIFICATION_API_URL="$(cat "$work/env-CLASSIFICATION_API_URL")" NA_TOKEN_PATH="$work/na-token" \
      REPO_URL="https://github.com/jfillman/gitops-${APP:-gate-api}" REVISION="${REV-$SHA}" GATE_NAME="$GATE" \
      PIPELINE_RUN_NAME="$GATE-x1" NAMESPACE="app-${APP:-gate-api}-cicd" bash "$work/${STEP:-step.sh}" ) > "$FX/out" 2>&1
  echo $? > "$FX/rc"
}
events() { [[ -f "$FX/events" ]] && wc -l < "$FX/events" | tr -d ' ' || echo 0; }

# last gate green: asks once, with the PR, head and app; records its verdict with the record's resourceVersion.
scenario last; run
expect "last: exit 0" "$(cat "$FX/rc")" 0
expect "last: one event" "$(events)" 1
expect "last: event type" "$(jq -r .context.type "$FX/events")" dev.hangar.release.promotion-ready.0.1.0
expect "last: event content" "$(jq -c .subject.content "$FX/events")" \
  "{\"appName\":\"gate-api\",\"repoUrl\":\"https://github.com/jfillman/gitops-gate-api\",\"prNumber\":\"53\",\"headSha\":\"$SHA\",\"lastGate\":\"sbom\"}"
expect "last: event id is 20 hex" "$(jq -r .context.id "$FX/events" | grep -cE '^[0-9a-f]{20}$')" 1
expect "last: ledger patch" "$(cat "$FX/patches")" '{"metadata":{"resourceVersion":"41"},"data":{"gate.111111111111.sbom":"success"}}'
id_first="$(jq -r .context.id "$FX/events")"

# the PR's file list cannot be read (API failure): never "nothing to promote" (that says the PR has no release file), no event, and a
# visible warning with the way to ask again. The step does not fail the gate (its contract), so it is not an exit 1.
scenario files-api-down; touch "$FX/tree-fail"; run
expect "files-api-down: exit 0 (never fails the gate)" "$(cat "$FX/rc")" 0
expect "files-api-down: no event" "$(events)" 0
expect "files-api-down: not reported as nothing to promote" "$(grep -c 'nothing to promote' "$FX/out")" 0
expect "files-api-down: says the read failed" "$(grep -c 'could not read .*files.*no promotion asked' "$FX/out")" 1

# another gate still running and no ledger entry for it: waits for it.
scenario peer-running
jq '.check_runs |= map(if .name == "Pipelines as Code CI / values-" then .status = "in_progress" | .conclusion = null else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run
expect "peer-running: no event" "$(events)" 0
expect "peer-running: says why" "$(grep -c 'values (in_progress)' "$FX/out")" 1

# two gates finishing together: the other one's check run is still in progress but its verdict is in the ledger.
scenario together
jq '.check_runs |= map(if .name == "Pipelines as Code CI / values-" then .status = "in_progress" | .conclusion = null else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
jq '.items[1].data["gate.111111111111.values"] = "success"' "$FX/records.json" > "$FX/x" && mv "$FX/x" "$FX/records.json"
run
expect "together: one event" "$(events)" 1

# the ledger outranks a green check run: a /retest that went red is red.
scenario ledger-red
jq '.items[1].data["gate.111111111111.itsm"] = "failure"' "$FX/records.json" > "$FX/x" && mv "$FX/x" "$FX/records.json"
run
expect "ledger-red: no event" "$(events)" 0
expect "ledger-red: says itsm" "$(grep -c 'itsm (failure)' "$FX/out")" 1

# this gate red: recorded, nothing asked.
scenario own-red; echo failure > "$FX/gate/verdict"; run
expect "own-red: no event" "$(events)" 0
expect "own-red: verdict recorded" "$(jq -r '.data["gate.111111111111.sbom"]' "$FX/patches")" failure

# an advisory gate (qa) finishing last still asks; a missing required gate does not.
scenario advisory-last qa; run
expect "advisory-last: one event" "$(events)" 1
scenario missing; jq '.check_runs |= map(select(.name != "Pipelines as Code CI / policy-validation-"))' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run
expect "missing: no event" "$(events)" 0

# already promoted, or a promotion running: nothing; after a refused promotion the next attempt gets a new id.
scenario promoted
jq '.check_runs += [{name: "Pipelines as Code CI / image-promotion-", status: "completed", conclusion: "success", started_at: "2026-10-28T10:05:00Z"}]' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run; expect "promoted: no event" "$(events)" 0
scenario promoting
jq '.check_runs += [{name: "Pipelines as Code CI / image-promotion-", status: "in_progress", conclusion: null, started_at: "2026-10-28T10:05:00Z"}]' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run; expect "promoting: no event" "$(events)" 0
scenario retry
jq '.check_runs += [{name: "Pipelines as Code CI / image-promotion-", status: "completed", conclusion: "failure", started_at: "2026-10-28T10:05:00Z"}]' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run
expect "retry: one event" "$(events)" 1
[[ "$(jq -r .context.id "$FX/events")" != "${id_first}" ]] && echo "ok   retry: a new attempt id" || { echo "FAIL retry: same id as the first attempt"; fail=1; }

# ---- the attempt id (gitops-backstage#303, 2026-11-14): every image-promotion check run on the commit counts, not only the
# newest per name, so each new attempt after a failed one gets a new id.
failed_run() { # <n> <fx>: n earlier failed image-promotion check runs
  jq --argjson n "$1" '.check_runs += [range($n) | {name: "Pipelines as Code CI / image-promotion-", status: "completed", conclusion: "failure",
      started_at: ("2026-10-28T10:0" + (. + 5 | tostring) + ":00Z")}]' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
}
ids=""
for n in 0 1 2 3; do
  scenario "attempt$n"; failed_run "$n"; run
  expect "attempt$n: one event" "$(events)" 1
  ids="${ids}$(jq -r .context.id "$FX/events")"$'\n'
done
expect "0,1,2,3 prior attempts: four distinct ids" "$(printf '%s' "${ids}" | sort -u | grep -c .)" 4
# the same state read by two gates finishing at the same moment: the same id (one run).
scenario concurrent-a; failed_run 2; run; a="$(jq -r .context.id "$FX/events")"
scenario concurrent-b; failed_run 2; run; b="$(jq -r .context.id "$FX/events")"
expect "two concurrent gates, 2 prior attempts: same id" "$a" "$b"
expect "attempts counted over filter=all" "$(grep -c 'filter=all' "$FX/check-urls")" 1
# more than one page of check runs (100 per page): all pages are read.
scenario paged; failed_run 2
jq '.check_runs = ([range(120) | {name: "Other / noise", status: "completed", conclusion: "success", started_at: "2026-10-28T09:00:00Z"}] + .check_runs)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run
expect "paged: same id as 2 prior attempts" "$(jq -r .context.id "$FX/events")" "$a"
expect "paged: two pages read" "$(grep -c 'filter=all' "$FX/check-urls")" 2
# a listing that cannot be read: nothing asked (never a guessed id).
scenario count-fails; failed_run 1; touch "$FX/fail-all"; run
expect "count-fails: no event" "$(events)" 0
expect "count-fails: exit 0" "$(cat "$FX/rc")" 0
# a finished promote run whose id the count did not move past (its check run is not named like a gate, or the listing lags): the
# check run's external_id is the promote TaskRun's name (promote-<id>-promote), so the next attempt skips that id.
finished_run() { # <attempt>: a completed check run left by the promote run of this attempt's id
  local idk
  idk="$(printf '%s' "jfillman/gitops-gate-api#53@${SHA}#$1" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-20)"
  jq --arg e "promote-${idk}-promote" '.check_runs += [{name: "Other / left-over", status: "completed", conclusion: "failure", external_id: $e, completed_at: "2026-10-28T10:06:00Z", started_at: "2026-10-28T10:05:00Z"}]' \
    "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
  echo "${idk}"
}
scenario id-finished; id0="$(finished_run 0)"
run
expect "id finished: one event" "$(events)" 1
[[ "$(jq -r .context.id "$FX/events")" != "${id0}" ]] && echo "ok   id finished: not the finished run's id" || { echo "FAIL id finished: reused ${id0}"; fail=1; }
# a promote run with this id that has not finished (in progress): the same id (the Trigger's refusal is the right outcome).
scenario still-running
id0="$(printf '%s' "jfillman/gitops-gate-api#53@${SHA}#0" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-20)"
jq --arg e "promote-${id0}-promote" '.check_runs += [{name: "Other / left-over", status: "in_progress", conclusion: null, external_id: $e, started_at: "2026-10-28T10:05:00Z"}]' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run
expect "still running: same id" "$(jq -r .context.id "$FX/events")" "${id0}"
# ten finished runs: no event, and the PR says so.
scenario exhausted
for k in 0 1 2 3 4 5 6 7 8 9; do finished_run "$k" >/dev/null; done
run
expect "exhausted: no event" "$(events)" 0
expect "exhausted: the PR is told" "$(grep -c 'was not started again' "$FX/posted")" 1

# the record changed underneath: the patch is retried with the new resourceVersion read again.
scenario conflict; touch "$FX/conflict-once"; run
expect "conflict: two patches" "$(wc -l < "$FX/patches" | tr -d ' ')" 2
expect "conflict: one event" "$(events)" 1

# no release record (a PR made by hand): the check runs alone decide.
scenario no-record; echo '{"items":[]}' > "$FX/records.json"; run
expect "no-record: one event" "$(events)" 1
expect "no-record: no patch" "$([[ -f "$FX/patches" ]] && echo yes || echo no)" no

# stale commit, merged PR, not a release PR, no release file: nothing recorded, nothing asked.
scenario stale; REV=2222222222222222222222222222222222222222 run
expect "stale: no event" "$(events)" 0
expect "stale: no patch" "$([[ -f "$FX/patches" ]] && echo yes || echo no)" no
scenario merged; jq '.merged = true | .state = "closed"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"; run
expect "merged: no event" "$(events)" 0
scenario not-release; jq '.head.ref = "fix-values"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"; run
expect "not-release: no event" "$(events)" 0
scenario no-release-file; echo '[{"filename":"hangar-prod/prod/values.yaml"}]' > "$FX/files.json"; run
expect "no-release-file: no event" "$(events)" 0
expect "no-release-file: exit 0" "$(cat "$FX/rc")" 0

# ---- CG-4: n/a (change-aware release gates, spec section 6.2). The run's classify step claims a gate does not apply (the claim file);
# the direct writer records n/a only when glidepath-api's stored classification (GET) and the matrix say the same, and a claim that
# does not hold is recorded as a failure. n/a counts as satisfied in the fan-in. What kind the PR is, not its branch name, decides
# whether it promotes anything; with no answer from glidepath-api the old rule stands: only a release-* branch.
classified() { # kind fileClasses-json [renderCheck]: glidepath-api's stored classification of the head
  jq -n --arg k "$1" --argjson fc "$2" --arg rc "${3:-none}" --arg sha "$SHA" \
    '{head: $sha, kind: $k, renderCheck: $rc, envs: [{cluster: "hangar-prod", env: "prod", kind: $k, fileClasses: $fc}]}' > "$FX/cls.json"
}
claims() { printf '%s' "$1" > "$FX/gate/claim"; }   # <source>|<kind>|<applicability>, as the comment step writes it
ledger_verdict() { jq -r --arg k "gate.${SHA:0:12}.${GATE}" '.data[$k] // "none"' "$FX/patches" 2>/dev/null || echo none; }
# a hand config change on a branch that is not release-*: this gate (sbom) is n/a, recorded n/a, nothing is promoted or asked.
scenario na-config; jq '.head.ref = "fix-replicas"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"; classified config '["manifest"]'; claims 'api|config|n/a'; run
expect "na-config: ledger says n/a (never success)" "$(ledger_verdict)" "n/a"
expect "na-config: asked glidepath-api with the task's own token" "$(grep -c 'na-tok' "$FX/cls-calls")" 1
expect "na-config: it promotes nothing: no event, exit 0" "$(events)/$(cat "$FX/rc")" 0/0
expect "na-config: says what kind it is" "$(grep -c 'is a config change' "$FX/out")" 1
# the same on a release-* branch, edited in release.yaml (a #96-style replicas change): still a config change, still promotes nothing.
scenario na-config-release-branch; classified config '["manifest"]'; claims 'api|config|n/a'; run
expect "na-config-release-branch: ledger n/a, no event" "$(ledger_verdict)/$(events)" "n/a/0"
# negative: the run says n/a, glidepath-api's stored classification says an image release: a failure, never n/a, never a promotion.
scenario na-mismatch; classified image-release '["values"]'; claims 'api|config|n/a'; run
expect "na-mismatch: ledger says failure" "$(ledger_verdict)" failure
expect "na-mismatch: says classification mismatch" "$(grep -c 'classification mismatch' "$FX/out")" 1
expect "na-mismatch: no event" "$(events)" 0
# negative: the run says n/a for a gate that applies to the kind (provenance on a config change): a failure.
scenario na-applies; GATE=provenance; classified config '["manifest"]'; claims 'api|config|n/a'; run
expect "na-applies: ledger says failure" "$(ledger_verdict)" failure
# negative: the run named another kind than the one stored.
scenario na-wrong-kind; classified config '["manifest"]'; claims 'api|no-op|n/a'; run
expect "na-wrong-kind: ledger says failure" "$(ledger_verdict)" failure
# fail closed: glidepath-api does not answer, so the claim cannot be checked: a failure, not n/a. (Unreachable, 404, a fallback claim.)
scenario na-down; touch "$FX/cls-down"; claims 'api|config|n/a'; run
expect "na-down: ledger says failure" "$(ledger_verdict)" failure
scenario na-404; claims 'api|config|n/a'; run
expect "na-404: ledger says failure" "$(ledger_verdict)" failure
scenario na-fallback-claim; classified config '["manifest"]'; claims 'fallback|image-release|n/a'; run
expect "na-fallback-claim: ledger says failure" "$(ledger_verdict)" failure
# a gate that ran (applicability run) on an image release records success as before.
scenario na-run; classified image-release '["values"]'; claims 'api|image-release|run'; run
expect "na-run: success, one event" "$(ledger_verdict)/$(events)" "success/1"
# narrowing: values on a config change that touches no values file is n/a; the same change touching a values file is judged.
scenario na-values-narrowed values; classified config '["manifest"]'; claims 'api|config|n/a'; run
expect "na-values-narrowed: n/a" "$(ledger_verdict)" "n/a"
scenario na-values-judged values; classified config '["values"]'; claims 'api|config|n/a'; run
expect "na-values-judged: a values file changed, so n/a is a mismatch" "$(ledger_verdict)" failure
# fan-in: an n/a peer in the ledger is satisfied (its check is not waited for), and nothing else is: a failed peer still holds.
scenario na-peer; classified image-release '["values"]'; claims 'api|image-release|run'
jq '.items[1].data["gate.111111111111.values"] = "n/a"' "$FX/records.json" > "$FX/x" && mv "$FX/x" "$FX/records.json"
jq '.check_runs |= map(if .name == "Pipelines as Code CI / values-" then .status = "in_progress" | .conclusion = null else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"; run
expect "na-peer: an n/a peer counts: one event" "$(events)" 1
scenario na-peer-failed; classified image-release '["values"]'; claims 'api|image-release|run'
jq '.items[1].data["gate.111111111111.values"] = "failure"' "$FX/records.json" > "$FX/x" && mv "$FX/x" "$FX/records.json"; run
expect "na-peer-failed: no event" "$(events)" 0
# the kind, not the branch: a hand image edit on a branch that is not release-* promotes (glidepath-api says image-release)...
scenario kind-not-branch; jq '.head.ref = "hand-edit"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"; classified image-release '["values"]'; claims 'api|image-release|run'; run
expect "kind-not-branch: image-release on a non-release branch: one event" "$(events)" 1
# ...a rollback does too, and with no answer from glidepath-api the old rule stands (a non-release branch promotes nothing).
scenario kind-rollback; jq '.head.ref = "hand-edit"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"; classified rollback '["values"]'; claims 'api|rollback|run'; run
expect "kind-rollback: one event" "$(events)" 1
scenario kind-unanswered; jq '.head.ref = "hand-edit"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"; touch "$FX/cls-down"; run
expect "kind-unanswered: a non-release branch promotes nothing" "$(events)" 0
expect "kind-unanswered: says it judged an image release (fail closed)" "$(grep -c 'judged as an image release' "$FX/out")" 1

# ---- image-promotion n/a: a required check that only the promotion fan-in ever starts, so a PR that is not a release PR would stay
# BLOCKED on it. The fan-in posts it completed and neutral, titled n/a, once per commit; a release PR never gets it. "Not a release PR"
# is decided by the fan-in's own two exits (the change kind / release-* rule, and no <cluster>/<env>/release.yaml in the files).
na_posts() { [[ -f "$FX/check-posts" ]] && wc -l < "$FX/check-posts" | tr -d ' ' || echo 0; }
# the release PR of the first scenario: asks for promotion and posts no n/a, whichever gate finishes last.
scenario ip-release; run
expect "ip-release: asks for promotion" "$(events)" 1
expect "ip-release: no n/a posted" "$(na_posts)" 0
scenario ip-release-waiting; jq '.check_runs |= map(if .name == "Pipelines as Code CI / values-" then .status = "in_progress" | .conclusion = null else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"; run
expect "ip-release-waiting: no event, no n/a (a gate still running)" "$(events)/$(na_posts)" 0/0
scenario ip-release-red; echo failure > "$FX/gate/verdict"; run
expect "ip-release-red: no n/a" "$(na_posts)" 0
# a release PR with no answer from glidepath-api (release-* branch, the old rule) is still a release PR.
scenario ip-release-unanswered; touch "$FX/cls-down"; run
expect "ip-release-unanswered: event, no n/a" "$(events)/$(na_posts)" 1/0
# a PR that is not a release (glidepath-api confirms a no-op change on a branch that is not release-*): one completed neutral n/a check, the real name.
scenario ip-na-branch; jq '.head.ref = "fix-values"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"; classified no-op '[]'; claims 'api|no-op|n/a'; run
expect "ip-na-branch: no event" "$(events)" 0
expect "ip-na-branch: one check posted" "$(na_posts)" 1
expect "ip-na-branch: name is <applicationName> / image-promotion-" "$(jq -r .name "$FX/check-posts")" "Glidepath / image-promotion-"
expect "ip-na-branch: completed neutral on the head" "$(jq -r '[.status, .conclusion, .head_sha] | join(" ")' "$FX/check-posts")" "completed neutral $SHA"
expect "ip-na-branch: titled n/a" "$(jq -r .output.title "$FX/check-posts")" "n/a: not a release PR"
expect "ip-na-branch: summary starts n/a" "$(jq -r '.output.summary | startswith("n/a: ")' "$FX/check-posts")" true
expect "ip-na-branch: exit 0" "$(cat "$FX/rc")" 0
# the same by change kind: a docs/config change on a release-* branch, with glidepath-api answering.
scenario ip-na-kind; classified config '["manifest"]'; claims 'api|config|n/a'; run
expect "ip-na-kind: one n/a check, no event" "$(na_posts)/$(events)" 1/0
# a hand image edit on a branch that is not release-* IS a release (the kind decides): no n/a.
scenario ip-kind-image; jq '.head.ref = "hand-edit"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"; classified image-release '["values"]'; claims 'api|image-release|run'; run
expect "ip-kind-image: event, no n/a" "$(events)/$(na_posts)" 1/0
# no release file in the PR: nothing to promote, so n/a too.
scenario ip-na-no-file; echo '[{"filename":"hangar-prod/prod/values.yaml"}]' > "$FX/files.json"; run
expect "ip-na-no-file: one n/a check, no event" "$(na_posts)/$(events)" 1/0
# a failed gate on a non-release PR still gets it (the PR is blocked by the red gate, not by a missing check).
scenario ip-na-red; jq '.head.ref = "fix-values"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"; classified no-op '[]'; claims 'api|no-op|n/a'; echo failure > "$FX/gate/verdict"; run
expect "ip-na-red: one n/a check" "$(na_posts)" 1
# once: when image-promotion is already reported on the commit (another gate got there first), nothing more is posted.
scenario ip-na-once; jq '.head.ref = "fix-values"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"; classified no-op '[]'; claims 'api|no-op|n/a'
jq '.check_runs += [{name: "Glidepath / image-promotion-", status: "completed", conclusion: "neutral", started_at: "2026-10-28T10:05:00Z", output: {title: "n/a: not a release PR"}}]' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"; run
expect "ip-na-once: nothing posted again" "$(na_posts)" 0
# the check cannot be posted, or the listing cannot be read: a warning, the gate's own exit stays 0.
scenario ip-na-post-fails; jq '.head.ref = "fix-values"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"; classified no-op '[]'; claims 'api|no-op|n/a'; touch "$FX/post-fail"; run
expect "ip-na-post-fails: exit 0, says so" "$(cat "$FX/rc")/$(grep -c 'could not post the image-promotion n/a' "$FX/out")" 0/1
# review findings (glidepath#318): n/a only on a CONFIRMED non-release result.
# classification unavailable (unreachable, and 404) on a branch that is not release-*: the branch rule stops the promotion, but proves nothing: no n/a.
scenario ip-cls-down; jq '.head.ref = "hand-edit"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"; touch "$FX/cls-down"; run
expect "ip-cls-down: no n/a, no event" "$(na_posts)/$(events)" 0/0
scenario ip-cls-404; jq '.head.ref = "hand-edit"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"; run
expect "ip-cls-404: no n/a, no event" "$(na_posts)/$(events)" 0/0
# an n/a left on the commit is not "already promoted": the next run, classified an image release, still promotes (and attempt ids ignore it).
scenario ip-na-then-release; jq '.head.ref = "hand-edit"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"; classified image-release '["values"]'; claims 'api|image-release|run'
jq '.check_runs += [{name: "Pipelines as Code CI / image-promotion-", status: "completed", conclusion: "neutral", started_at: "2026-10-28T10:05:00Z", output: {title: "n/a: not a release PR"}}]' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"; run
expect "ip-na-then-release: promotes (one event, not already promoted)" "$(events)/$(grep -c 'already promoted' "$FX/out")" 1/0
expect "ip-na-then-release: same attempt id as with no n/a" "$(jq -r .context.id "$FX/events")" "$id_first"
# a real success is still "already promoted".
scenario ip-real-promoted; jq '.check_runs += [{name: "Pipelines as Code CI / image-promotion-", status: "completed", conclusion: "success", started_at: "2026-10-28T10:05:00Z", output: {title: "Promoted"}}]' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"; run
expect "ip-real-promoted: no event" "$(events)" 0
# the PR's files: release.yaml on page 2 is found (no n/a, asks); a failing page 2, or a list at the cap, posts nothing.
files_pages() { jq -nc --arg last "$1" '[range(100) | {filename: ("docs/f" + tostring + ".md")}] + [{filename: $last}]' > "$FX/files.json"; }
scenario ip-files-p2; files_pages 'hangar-prod/prod/release.yaml'; run
expect "ip-files-p2: release.yaml on page 2: event, no n/a" "$(events)/$(na_posts)" 1/0
scenario ip-files-p2-none; files_pages 'docs/last.md'; run
expect "ip-files-p2-none: complete list, no release file: n/a" "$(na_posts)/$(events)" 1/0
scenario ip-files-p2-fails; files_pages 'hangar-prod/prod/release.yaml'; touch "$FX/tree-fail-base"; run
expect "ip-files-p2-fails: no n/a, no event, exit 0" "$(na_posts)/$(events)/$(cat "$FX/rc")" 0/0/0
# the evidence is the commit's own trees: the PR moves A -> B (B has no release file) while it is read; the fan-in must read A's tree
# (the fake serves only A's commit and refuses anything else), find A's release change, and post no n/a.
scenario ip-head-aba; echo '[{"filename":"hangar-prod/prod/release.yaml"}]' > "$FX/files.json"; echo '[{"filename":"docs/b.md"}]' > "$FX/files-b.json"
jq '.head.sha = "3333333333333333333333333333333333333333"' "$FX/pr.json" > "$FX/pr-b.json"; run
expect "ip-head-aba: release change at A: event, no n/a" "$(events)/$(na_posts)" 1/0
expect "ip-head-aba: no request for a commit, tree or compare the scenario did not expect" "$([[ -f "$FX/unexpected" ]] && cat "$FX/unexpected" || echo none)" none
expect "ip-head-aba: the event is for A" "$(jq -r .subject.content.headSha "$FX/events")" "$SHA"
# a release.yaml whose blob differs from the merge base's is a change; the same blob is not; a removed one is.
scenario ip-blob-changed; echo '[{"filename":"hangar-prod/prod/release.yaml"}]' > "$FX/files.json"; echo '{"hangar-prod/prod/release.yaml":"old"}' > "$FX/base-blobs.json"; run
expect "ip-blob-changed: different blob: event, no n/a" "$(events)/$(na_posts)" 1/0
scenario ip-blob-same; echo '[{"filename":"hangar-prod/prod/release.yaml"}]' > "$FX/files.json"; echo '{"hangar-prod/prod/release.yaml":"new"}' > "$FX/base-blobs.json"; run
expect "ip-blob-same: same blob: n/a, no event" "$(na_posts)/$(events)" 1/0
scenario ip-blob-removed; echo '[{"filename":"docs/a.md"}]' > "$FX/files.json"; echo '{"hangar-prod/prod/release.yaml":"old"}' > "$FX/base-blobs.json"; run
expect "ip-blob-removed: a removed release file is a change: no n/a" "$(na_posts)" 0
scenario ip-tree-truncated; echo '[{"filename":"docs/a.md"}]' > "$FX/files.json"; touch "$FX/tree-truncated"; run
expect "ip-tree-truncated: nothing posted, no event, exit 0" "$(na_posts)/$(events)/$(cat "$FX/rc")" 0/0/0
scenario ip-compare-fails; echo '[{"filename":"docs/a.md"}]' > "$FX/files.json"; touch "$FX/compare-fail"; run
expect "ip-compare-fails: nothing posted" "$(na_posts)/$(events)" 0/0
scenario ip-no-release-change; echo '[{"filename":"docs/a.md"}]' > "$FX/files.json"; run
expect "ip-no-release-change: n/a" "$(na_posts)/$(events)" 1/0
# the neutral n/a is satisfied wherever the catalog reads image-promotion (glidepath-catalog.neutralOkJq): success, only for n/a.
ok_jq="$(grep -F '(if .conclusion == "neutral" and' charts/glidepath-catalog/templates/_helpers.tpl | head -1)"
[[ -n "${ok_jq}" ]] || { echo "FAIL neutralOkJq not found in the rendered detect-bypass-merge"; fail=1; }
neutral_of() { # <gate> <title> [n/a gates, as a JSON array]: the conclusion neutralOkJq reads a neutral check as
  jq -rn --arg g "$1" --arg t "$2" --argjson ext '{"agent-scope":"Clearance / agent-scope"}' --argjson na "${3:-[]}" \
    "{conclusion: \"neutral\", output: {title: \$t}} | (${ok_jq}) | .conclusion"
}
expect "neutralOk: image-promotion n/a reads as success" "$(neutral_of image-promotion 'n/a: not a release PR')" success
expect "neutralOk: another title stays neutral" "$(neutral_of image-promotion 'something else')" neutral
expect "neutralOk: a Glidepath gate's neutral n/a stays neutral when the classification does not make it n/a" "$(neutral_of sbom 'n/a: not a release PR')" neutral
# orchestrated mode (GO-3): the plan task posts a completed neutral "n/a: <kind>" for a gate the change makes n/a.
expect "neutralOk: a gate's neutral n/a reads as success when the classification makes that gate n/a" "$(neutral_of sbom 'n/a: config' '["sbom"]')" success
expect "neutralOk: ... but only for that gate" "$(neutral_of values 'n/a: config' '["sbom"]')" neutral
expect "neutralOk: ... and only a title that says n/a" "$(neutral_of sbom 'something else' '["sbom"]')" neutral
expect "neutralOk: ... an ordinary neutral of an n/a gate is not a pass" "$(neutral_of sbom '' '["sbom"]')" neutral
failed_of() { jq -rn --arg g sbom --argjson ext '{}' --argjson na '["sbom"]' "{conclusion: \"failure\", output: {title: \"n/a not accepted\"}} | (${ok_jq}) | .conclusion"; }
expect "neutralOk: ... a failed n/a claim is no neutral at all" "$(failed_of)" failure
# every reader that applies neutralOkJq binds $na (jq would not compile otherwise), and the lookup that fills it is in the same task.
for t in comment-pr-check-result wait-for-release-guardrails promote detect-bypass-merge release-log-emit; do
  r="$(helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml --set promotion.enabled=true --set promotion.pinDigest=true --set registries.flight.namespace=riley-roooo --show-only "templates/tasks/$t.yaml" 2>&1)"
  uses="$(grep -c 'if .conclusion == "neutral" and' <<<"${r}")"; binds="$(grep -c -- '--argjson na "$(na_json)"' <<<"${r}")"
  expect "neutralOk: $t binds \$na on every jq that applies it ($uses uses)" "$([[ "${uses}" -gt 0 && "${binds}" -ge "${uses}" ]] && echo yes || echo "no (${uses} uses, ${binds} binds)")" yes
  expect "neutralOk: $t has na_json defined" "$([[ "${r}" == *"na_json() {"* ]] && echo yes || echo no)" yes
done

# releaseGuardrailOverridesByApp: image-scan is red (the trixie base CVEs) on every scenario below.
scan_red() { jq '.check_runs |= map(if .name == "Pipelines as Code CI / image-scan-" then .conclusion = "failure" else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"; }
# backstage, sbom last and green, image-scan red: image-scan is advisory for backstage, so it asks.
scenario app-advisory; scan_red; APP=backstage run
expect "app-advisory: one event" "$(events)" 1
expect "app-advisory: app is backstage" "$(jq -r .subject.content.appName "$FX/events" 2>/dev/null)" backstage
expect "app-advisory: says why" "$(grep -c 'advisory for backstage (catalog releaseGuardrailOverridesByApp), not waited for: image-scan' "$FX/out")" 1
# another app with the same red image-scan: still held.
scenario app-other; scan_red; APP=gate-api run
expect "app-other: no event" "$(events)" 0
expect "app-other: says image-scan" "$(grep -c 'image-scan (failure)' "$FX/out")" 1
# image-scan itself finishing last, red: for backstage it still asks (else an advisory gate that finished last would
# leave the release unpromoted), and its red verdict is recorded in the ledger as it is.
scenario app-advisory-last image-scan; echo failure > "$FX/gate/verdict"; APP=backstage run
expect "app-advisory-last: one event" "$(events)" 1
expect "app-advisory-last: verdict recorded" "$(jq -r '.data["gate.111111111111.image-scan"]' "$FX/patches")" failure
scenario app-other-last image-scan; echo failure > "$FX/gate/verdict"; APP=gate-api run
expect "app-other-last: no event" "$(events)" 0
# a red required gate still holds backstage: only the listed gate is advisory.
scenario app-advisory-sbom-red; scan_red
jq '.items[1].data["gate.111111111111.values"] = "failure"' "$FX/records.json" > "$FX/x" && mv "$FX/x" "$FX/records.json"
APP=backstage run
expect "app-advisory-sbom-red: no event" "$(events)" 0
expect "app-advisory-sbom-red: says values" "$(grep -c 'values (failure)' "$FX/out")" 1
# without the override (chart default render) backstage is held like any app: the lookup comes from the values.
scenario app-no-override; scan_red; APP=backstage STEP=step-noapp.sh run
expect "app-no-override: no event" "$(events)" 0

# the run's tasks timeout: Tekton counts finally against it, so a green run that is past it ends timed out (red).
GATE_TIMEOUTS='{"tasks":"8m0s","finally":"4m","pipeline":"12m"}'
started() { # <seconds ago> [timeouts json]: this gate's PipelineRun
  jq -n --arg s "$(date -u -r $(( $(date -u +%s) - $1 )) +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$(( $(date -u +%s) - $1 ))" +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson t "${2:-$GATE_TIMEOUTS}" \
    '{spec: {timeouts: $t}, status: {startTime: $s}}' > "$FX/pipelinerun.json"
}
scenario in-time; started 300; run
expect "in-time: one event" "$(events)" 1
expect "in-time: success recorded" "$(jq -r '.data["gate.111111111111.sbom"]' "$FX/patches")" success
scenario timed-out; started 500; run
expect "timed-out: no event" "$(events)" 0
expect "timed-out: failure recorded" "$(jq -r '.data["gate.111111111111.sbom"]' "$FX/patches")" failure
expect "timed-out: says why" "$(grep -c 'past its tasks timeout' "$FX/out")" 1
scenario near; started 450; run
expect "near: no event" "$(events)" 0
expect "near: no patch" "$([[ -f "$FX/patches" ]] && echo yes || echo no)" no
expect "near: exit 0" "$(cat "$FX/rc")" 0
# no timeouts.tasks: the pipeline timeout is the deadline (1h0m0s parses).
scenario pipeline-only; started 500 '{"pipeline":"1h0m0s"}'; run
expect "pipeline-only: one event" "$(events)" 1
scenario pipeline-only-late; started 3700 '{"pipeline":"1h0m0s"}'; run
expect "pipeline-only-late: failure recorded" "$(jq -r '.data["gate.111111111111.sbom"]' "$FX/patches")" failure
# a red verdict is never re-judged: still recorded red, the run is not read.
scenario late-red; started 500; echo failure > "$FX/gate/verdict"; run
expect "late-red: failure recorded" "$(jq -r '.data["gate.111111111111.sbom"]' "$FX/patches")" failure

# ---- C-7: Clearance's check runs (exact names, another App) count as required gates, and are waited for briefly.
cc_checks() { # <identity-status> <scope-status>: every Glidepath gate green but sbom (running), Clearance's as given
  jq --arg i "$1" --arg sc "$2" '.check_runs |= (map(select(.name | test("agent-gates") | not))
      + [{name: "Clearance / agent-identity", status: (if $i == "success" or $i == "failure" then "completed" else $i end), conclusion: (if $i == "success" or $i == "failure" then $i else null end), started_at: "2026-10-28T10:00:00Z"},
         {name: "Clearance / agent-scope", status: (if $sc == "success" or $sc == "failure" then "completed" else $sc end), conclusion: (if $sc == "success" or $sc == "failure" then $sc else null end), started_at: "2026-10-28T10:00:00Z"}])' \
    "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
}
STEP=step-clearance.sh
scenario cc-green; cc_checks success success; run
expect "clearance green: one event" "$(events)" 1
scenario cc-neutral; cc_checks success success
jq '(.check_runs[] | select(.name == "Clearance / agent-identity")).conclusion = "neutral"' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"; run
expect "clearance unattested (neutral): one event" "$(events)" 1
# The propose class: agent-scope neutral titled "needs a person: ..." is pending, not success: no promotion on it, until Clearance
# replaces it with success (a person merged) -- never on the strength of the neutral alone, and never when an agent merged (failure).
scenario cc-needs-person; cc_checks success success
jq '(.check_runs[] | select(.name == "Clearance / agent-scope")) |= (.conclusion = "neutral" | .output = {title: "needs a person: cicd.yaml"})' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"; run
expect "clearance needs-a-person (neutral): no event" "$(events)" 0
scenario cc-red; cc_checks success failure; run
expect "clearance scope red: no event" "$(events)" 0
expect "clearance scope red: says so" "$(grep -c 'agent-scope (failure)' "$FX/out")" 1
scenario cc-late; cc_checks success in_progress; cp "$FX/checks.json" "$FX/later.json"
jq '(.check_runs[] | select(.name == "Clearance / agent-scope")) |= (.status = "completed" | .conclusion = "success")' "$FX/later.json" > "$FX/x" && mv "$FX/x" "$FX/later.json"
run
expect "clearance lands after the last gate: one event" "$(events)" 1
scenario cc-never; cc_checks success success
jq '.check_runs |= map(select(.name != "Clearance / agent-scope"))' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"; run
expect "clearance never reports (App not installed): no event" "$(events)" 0
expect "clearance never reports: says agent-scope is missing" "$(grep -c 'agent-scope (missing)' "$FX/out")" 1
# the old Glidepath name is not accepted for it
scenario cc-impostor; cc_checks success success
jq '.check_runs |= map(if .name == "Clearance / agent-scope" then .name = "Pipelines as Code CI / agent-scope-" else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"; run
expect "a Glidepath-named agent-scope- does not count: no event" "$(events)" 0
STEP=

# ---- W-8: promotion.gateLedger.writer api. glidepath-api records the verdict (it derives it from the run; nothing is sent) and
# answers with this commit's ledger; the step never patches a ConfigMap, reads the other gates from the answer, and when the API
# does not answer decides from the check runs alone and exits 1 at the end (visible; onError: continue keeps the gate's verdict).
STEP=step-api.sh
gv() { # <outcome> <verdict> [ledger json] [code]
  local l="${3:-}"; [[ -n "$l" ]] || l='{}'
  jq -n --arg o "$1" --arg v "$2" --argjson l "$l" '{outcome: $o, verdict: $v, gate: "sbom", record: "release-tracking-abc", reason: "why", ledger: $l}' > "$FX/gv.json"
  [[ -z "${4:-}" ]] || echo "$4" > "$FX/gv-code"
}
expect "api: the step asks glidepath-api with retries and a bound, and no 4xx retry" \
  "$(grep -c -- '--retry 4 --retry-connrefused --retry-max-time 60' "$work/step-api.sh")/$(grep -c -- '--retry-all-errors' "$work/step-api.sh")" 1/0
expect "api: the step never patches a ConfigMap" "$(grep -c 'kubectl patch' "$work/step-api.sh")" 0
expect "api: the token is a projected one for glidepath-gate-verdict" \
  "$(yq -r '.spec.volumes[] | select(.name == "github-token-broker-token") | .projected.sources[] | select(.serviceAccountToken.path == "glidepath-api-token") | .serviceAccountToken.audience' "$work/task-api.yaml")" glidepath-gate-verdict
expect "direct: no glidepath-api token, no API URL" \
  "$(yq -r '[.spec.volumes[].projected.sources[]? | select(.serviceAccountToken.audience == "glidepath-gate-verdict")] | length' "$work/task-direct.yaml")/$(grep -c GLIDEPATH_API_URL "$work/task-direct.yaml")" 0/0

scenario api-last; gv recorded success '{"gate.111111111111.sbom":"success"}'; run
expect "api-last: exit 0" "$(cat "$FX/rc")" 0
expect "api-last: one event" "$(events)" 1
expect "api-last: no patch" "$([[ -f "$FX/patches" ]] && echo yes || echo no)" no
expect "api-last: one call, for this run, with the projected token" "$(cat "$FX/gv-calls")" \
  "http://glidepath-api.platform-system.svc.cluster.local:8080/v1/apps/gate-api/pipelineruns/sbom-x1/gate-verdict Authorization: Bearer gv-tok {}"
expect "api-last: says recorded" "$(grep -c 'gate ledger: recorded gate.111111111111.sbom=success' "$FX/out")" 1

# a peer still running on its check run, already green in the ledger glidepath-api answered: asks.
scenario api-peer; gv recorded success '{"gate.111111111111.sbom":"success","gate.111111111111.values":"success"}'
jq '.check_runs |= map(if .name == "Pipelines as Code CI / values-" then .status = "in_progress" | .conclusion = null else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run
expect "api-peer: the ledger's verdict counts: one event" "$(events)" 1
# and without it in the ledger, waits
scenario api-peer-missing; gv recorded success '{"gate.111111111111.sbom":"success"}'
jq '.check_runs |= map(if .name == "Pipelines as Code CI / values-" then .status = "in_progress" | .conclusion = null else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run
expect "api-peer-missing: no event" "$(events)" 0

# glidepath-api derived failure (the comment said success): failure decides.
scenario api-red; gv recorded failure '{"gate.111111111111.sbom":"failure"}'; run
expect "api-red: no event" "$(events)" 0
expect "api-red: says the API's verdict decides" "$(grep -c 'glidepath-api derived failure' "$FX/out")" 1
expect "api-red: exit 0" "$(cat "$FX/rc")" 0

scenario api-deferred; gv deferred ""; run
expect "api-deferred: no event, exit 0" "$(events)/$(cat "$FX/rc")" 0/0
scenario api-superseded; gv superseded ""; run
expect "api-superseded: no event, exit 0" "$(events)/$(cat "$FX/rc")" 0/0
expect "api-superseded: says a later run decides" "$(grep -c 'that run decides' "$FX/out")" 1
scenario api-no-record; gv no-record success; run
expect "api-no-record: decides from the check runs: one event, exit 0" "$(events)/$(cat "$FX/rc")" 1/0

# CG-4: glidepath-api records n/a (it checked the run's claim against its stored classification and the matrix itself): the step
# takes its answer, never checks again, and an n/a gate is satisfied. A config change promotes nothing.
scenario api-na; classified config '["manifest"]'; claims 'api|config|n/a'; gv recorded n/a '{"gate.111111111111.sbom":"n/a"}'; run
expect "api-na: says n/a was recorded" "$(grep -c 'gate ledger: recorded gate.111111111111.sbom=n/a' "$FX/out")" 1
expect "api-na: a config change promotes nothing" "$(events)/$(cat "$FX/rc")" 0/0
scenario api-na-image; classified image-release '["values"]'; gv recorded n/a '{"gate.111111111111.sbom":"n/a"}'; run
expect "api-na-image: n/a is green for the fan-in: one event" "$(events)" 1
scenario api-na-mismatch; gv recorded failure '{"gate.111111111111.sbom":"failure"}'; claims 'api|config|n/a'; run
expect "api-na-mismatch: glidepath-api's failure decides, no event" "$(events)" 0

# unanswered: unreachable, 503 after the retries, an older API (404), a refusal (403). Decides from the check runs alone, and fails
# visibly at the end.
for c in down 503 404 403; do
  scenario "api-$c"
  if [[ "$c" == down ]]; then touch "$FX/gv-down"; else jq -n '{error: "nope", rule: "GP-X"}' > "$FX/gv.json"; echo "$c" > "$FX/gv-code"; fi
  run
  expect "api-$c: still decides from the check runs (one event)" "$(events)" 1
  expect "api-$c: exit 1 (visible)" "$(cat "$FX/rc")" 1
  expect "api-$c: says it was not recorded" "$(grep -c 'did not record sbom for 1111111' "$FX/out")" 1
  expect "api-$c: no patch" "$([[ -f "$FX/patches" ]] && echo yes || echo no)" no
done
expect "api-404: says to upgrade glidepath-api" "$(grep -c 'upgrade glidepath-api first' "$work/fx-api-404/out")" 1
expect "api-down: HTTP 000" "$(grep -c 'HTTP 000' "$work/fx-api-down/out")" 1
STEP=

[[ "${fail}" == 0 ]] && echo "PASS promotion_fan_in_test" || exit 1
