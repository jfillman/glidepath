#!/usr/bin/env bash
# The promote Task and promote-image StepAction (ADR-0029 phase 2), as rendered. Runs each step's bash against a fake
# curl/oras/cosign that serve fixtures, and checks the refusals the rules require (PROM-01 Ground pin, PROM-03 red
# gate, PROM-06 foreign source, PROM-08 merged PR, no digest), the happy path's hand-off file, the workflow's failing step as the reason, an
# attestation from another request, and the check run's conclusion. With releaseGuardrailOverridesByApp (2026-10-28),
# PROM-03 skips a gate advisory for the promoted app only (backstage: image-scan) and still refuses it for any other.
# Needs helm, yq (mikefarah v4), jq and python3 (pyyaml).
# Usage: charts/glidepath-catalog/tests/promote_test.sh
set -u
cd "$(dirname "$0")/../../.."
export GATE_POLL_SECONDS=0
fail=0
work="$(mktemp -d)"
EX=charts/glidepath-catalog/tests/values.example.yaml
D=sha256:53de992b7d3b3f5965a10695b5b04a02cc0558807c0ad3a8f1c10971c3bd762d
SHA=1111111111111111111111111111111111111111

helm template t charts/glidepath-catalog -f "$EX" --show-only templates/tasks/promote.yaml > "$work/task.yaml" || exit 1
helm template t charts/glidepath-catalog -f "$EX" --show-only templates/stepactions/promote-image.yaml \
  --set promotion.promoter.repo=riley-roooo/flight-promoter --set registries.flight.namespace=riley-roooo > "$work/sa.yaml" || exit 1
python3 - "$work" <<'PY'
import sys, yaml
w = sys.argv[1]
for st in yaml.safe_load(open(f"{w}/task.yaml"))["spec"]["steps"]:
    if "script" in st:
        s = st["script"].replace("$(results.flight-ref.path)", f"{w}/res-flight-ref").replace("$(results.outcome.path)", f"{w}/res-outcome")
        open(f"{w}/{st['name']}.sh", "w").write(s)
sa = yaml.safe_load(open(f"{w}/sa.yaml"))["spec"]
open(f"{w}/copy.sh", "w").write(sa["script"])
# CG-4: the release step's env that carries the matrix, its jq and glidepath-api's URL (not script text), one file each.
for st in yaml.safe_load(open(f"{w}/task.yaml"))["spec"]["steps"]:
    if st["name"] == "release":
        for e in st["env"]:
            if e["name"] in ("GUARDRAIL_MATRIX", "APPLICABILITY_JQ", "CLASSIFICATION_API_URL"):
                open(f"{w}/env-{e['name']}", "w").write(e["value"])
open(f"{w}/copy.env", "w").write("".join(f"export {e['name']}='{e['value']}'\n" for e in sa["env"] if "$(" not in e["value"]))
PY
# The release step again, rendered with a per-app advisory gate (backstage: image-scan).
helm template t charts/glidepath-catalog -f "$EX" --show-only templates/tasks/promote.yaml \
  --set-json 'releaseGuardrailOverridesByApp={"backstage":{"image-scan":{"required":false}}}' \
  | yq '.spec.steps[] | select(.name == "release") | .script' > "$work/release-perapp.sh" || exit 1
[[ -s "$work/release-perapp.sh" ]] || { echo "FAIL: no release step in the per-app render"; exit 1; }

# --- fakes ------------------------------------------------------------------------------------------------------
mkdir -p "$work/bin"
cat > "$work/bin/curl" <<'EOF'
#!/usr/bin/env bash
# Serves $FX/<route> for the URL; logs "METHOD URL [body]" to $FX/calls. -w '\n%{http_code}' gets "\n200".
method=GET url="" data="" wcode=0 out=""
while (( $# )); do
  case "$1" in
    -o) out="$2"; shift ;;
    -X) method="$2"; shift ;;
    -d) data="$2"; shift ;;
    -w) wcode=1; shift ;;
    -H|--max-time|--retry) shift ;;
    http*) url="$1" ;;
  esac
  shift
done
[[ -n "$data" && "$method" == GET ]] && method=POST
echo "$method $url $( [[ -n "$data" ]] && { jq -c . <<<"$data" 2>/dev/null || echo "$data"; })" >> "$FX/calls"
route() {
  case "$method $url" in
    "POST "*promoter-token) echo broker ;;
    "GET "*/issues/*/comments*) echo comments.json ;;
    "POST "*/issues/*/comments|"PATCH "*/issues/comments/*) echo empty.json ;;
    "GET "*/classification*) echo classification.json ;;
    "GET "*/pulls/*/files*) echo files.json ;;
    "GET "*/pulls/*) echo pr.json ;;
    "GET "*/contents/.tekton/pull-request-gates.yaml) echo gates-file ;;   # only an orchestrated repository has it
    "GET "*/contents/*) echo release.yaml ;;
    "GET "*/check-runs*) if [[ -f "$FX/checks.first.json" ]]; then echo checks.first.json; else echo checks.json; fi ;;
    "POST "*/check-runs) echo check-created.json ;;
    "PATCH "*/check-runs/*) echo empty.json ;;
    "POST "*/dispatches) echo empty.json ;;
    "GET "*/runs\?*) echo runs.json ;;
    "GET "*/jobs*) echo jobs.json ;;
    *) echo none ;;
  esac
}
r="$(route)"
if [[ "$r" == broker && -f "$FX/broker-seq" ]]; then   # scripted broker: one line per call (conn | <status>), the last repeats
  echo x >> "$FX/broker-n"; n="$(wc -l < "$FX/broker-n")"; step="$(sed -n "${n}p" "$FX/broker-seq")"; [[ -n "$step" ]] || step="$(tail -1 "$FX/broker-seq")"
  [[ "$step" == conn ]] && { echo "curl: (7) connection refused" >&2; exit 7; }
  printf '{"token":"t"}\n%s' "$step"; exit 0
fi
if [[ -n "$out" ]]; then   # -o <file> -w '%{http_code}': the body goes to the file, the code to stdout (a missing fixture is a 404)
  if [[ -f "$FX/$r" ]]; then cat "$FX/$r" > "$out"; printf '200'; else echo '{}' > "$out"; printf '404'; fi
  exit 0
fi
if [[ "$r" == broker ]]; then printf '{"token":"t"}'; else cat "$FX/$r" 2>/dev/null || { echo "{}"; exit 22; }; fi
[[ "$r" == checks.first.json ]] && rm -f "$FX/checks.first.json"   # served once: the next read sees checks.json
(( wcode )) && printf '\n200'
exit 0
EOF
cat > "$work/bin/oras" <<'EOF'
#!/usr/bin/env bash
# oras resolve <ref>: $FX/oras-<sanitized ref> holds the digest, else "not found".
ref="${@: -1}"; f="$FX/oras-$(tr '/:@' '___' <<<"$ref")"
[[ -f "$f" ]] && { cat "$f"; exit 0; }; echo "not found: $ref" >&2; exit 1
EOF
cat > "$work/bin/cosign" <<'EOF'
#!/usr/bin/env bash
[[ -f "$FX/cosign.out" ]] && { cat "$FX/cosign.out"; exit 0; }; echo "no matching attestations" >&2; exit 1
EOF
chmod +x "$work/bin/"*
echo t > "$work/sa-token"

scenario() { # name -> fresh fixture dir in $FX, defaults for a promotable release
  FX="$work/fx-$1"; mkdir -p "$FX/w"; export FX
  echo '{"id":42}' > "$FX/check-created.json"; echo '{}' > "$FX/empty.json"; echo '[]' > "$FX/comments.json"
  jq -n --arg sha "$SHA" '{state: "open", merged: false, head: {sha: $sha}}' > "$FX/pr.json"
  echo '[{"filename":"hangar-prod/prod/release.yaml"}]' > "$FX/files.json"
  printf 'release:\n  image:\n    repository: ghcr.io/riley-roooo/boarding-api\n    tag: 2.0.5-832e475\n    digest: %s\n    source: ghcr.io/jfillman/boarding-api\nreleaseTracking:\n  releaseId: r1:hangar-prod/prod\n' "$D" > "$FX/release.yaml"
  jq -n '{check_runs: [ "sast","image-scan","provenance","sbom","values","itsm","policy-validation","agent-gates"
          | {name: ("Pipelines as Code CI / " + . + "-"), status: "completed", conclusion: "success", started_at: "2026-10-27T10:00:00Z"} ]}' > "$FX/checks.json"
}
run_step() { # step-file -> runs it with the fakes; exit code in $rc
  ( export PATH="$work/bin:$PATH" PROMOTE_WORK="$FX/w" PROMOTER_TOKEN_FILE="$work/sa-token" \
      GUARDRAIL_MATRIX="$(cat "$work/env-GUARDRAIL_MATRIX")" APPLICABILITY_JQ="$(cat "$work/env-APPLICABILITY_JQ")" \
      CLASSIFICATION_API_URL="$(cat "$work/env-CLASSIFICATION_API_URL")" NA_TOKEN_PATH="${NA_TOKEN_PATH-$work/sa-token}" \
      PROMOTER_TOKEN_URL=http://broker/promoter-token REPO_URL="${REPO_URL:-https://github.com/jfillman/gitops-boarding-api}" \
      PR_NUMBER=7 RUN_NAME=promote-run-abc GROUND_HOST=ghcr.io GROUND_NAMESPACE= FLIGHT_HOST=ghcr.io FLIGHT_NAMESPACE="${FLIGHT_NAMESPACE-riley-roooo}" REQUEST_ID=promote-run-abc
    # shellcheck disable=SC1091
    [[ "$1" == copy.sh ]] && source "$work/copy.env"
    bash "$work/$1" ) > "$FX/out" 2>&1
  rc=$?
}
expect_refusal() { # name pattern
  run_step release.sh
  if (( rc == 0 )) || ! grep -q -- "$2" "$FX/w/reason" 2>/dev/null; then
    echo "FAIL: $1: want a refusal matching '$2', got rc=$rc reason='$(cat "$FX/w/reason" 2>/dev/null)'"; tail -3 "$FX/out"; fail=1
  fi
  [[ ! -f "$FX/w/release.env" ]] || { echo "FAIL: $1 still wrote release.env"; fail=1; }
}

# --- release step -------------------------------------------------------------------------------------------------
scenario happy; run_step release.sh
if (( rc != 0 )); then echo "FAIL: happy release refused: $(cat "$FX/w/reason" 2>/dev/null)"; cat "$FX/out"; fail=1
else
  ( source "$FX/w/release.env"
    [[ "$SOURCE" == "ghcr.io/jfillman/boarding-api@$D" && "$PACKAGE" == boarding-api && "$TAG" == 2.0.5-832e475 \
       && "$RELEASE_ID" == r1:hangar-prod/prod && "$PULL_REQUEST" == "jfillman/gitops-boarding-api#7@$SHA" ]] \
      || { echo "FAIL: happy release.env: $(cat "$FX/w/release.env")"; exit 1; }
    [[ "$GATES" == *itsm=success* && "$GATES" != *image-promotion* ]] || { echo "FAIL: gates snapshot: $GATES"; exit 1; } ) || fail=1
  [[ "$(cat "$FX/w/check-id")" == 42 ]] || { echo "FAIL: the check run was not opened"; fail=1; }
  grep 'POST .*/check-runs' "$FX/calls" | grep -qF '"name":"Glidepath / image-promotion-"' \
    || { echo "FAIL: check run not named like a PaC gate (pipelinesAsCode.applicationName): $(grep check-runs "$FX/calls")"; fail=1; }
fi

# The gates' checks under the current PaC application name (catalog pipelinesAsCode.applicationName), some still under
# the legacy one (posted before the rename): both count. A check under any other name does not.
scenario renamed
jq '.check_runs |= map(if (.name | test("/ (sast|sbom|itsm)-$")) then .name |= sub("^Pipelines as Code CI"; "Glidepath") else . end)' \
  "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run_step release.sh
(( rc == 0 )) || { echo "FAIL: renamed: checks under the current and legacy names refused: $(cat "$FX/w/reason" 2>/dev/null)"; fail=1; }
scenario other-name
jq '.check_runs |= map(if .name == "Pipelines as Code CI / sbom-" then .name = "Some Other CI / sbom-" else . end)' \
  "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
expect_refusal other-name "sbom (missing)"

scenario merged; jq '.merged = true | .state = "closed"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"
expect_refusal merged "PROM-08"
scenario closed; jq '.state = "closed"' "$FX/pr.json" > "$FX/x" && mv "$FX/x" "$FX/pr.json"
expect_refusal closed "is closed"
scenario nodigest; yq -i 'del(.release.image.digest)' "$FX/release.yaml"
expect_refusal no-digest "pins no digest"
scenario prsource; yq -i '.release.image.source = "ghcr.io/jfillman/boarding-api-pr"' "$FX/release.yaml"
expect_refusal pr-source "PROM-06"
scenario groundpin; yq -i '.release.image.repository = "ghcr.io/jfillman/boarding-api"' "$FX/release.yaml"
expect_refusal ground-pin "pins ghcr.io/jfillman/boarding-api, not the Flight repository ghcr.io/riley-roooo/boarding-api.*PROM-01"
scenario noflightns; FLIGHT_NAMESPACE="" expect_refusal no-flight-namespace "registries.flight.namespace is not set"
scenario otherapp; yq -i '.release.image.source = "ghcr.io/jfillman/gate-api"' "$FX/release.yaml"
expect_refusal other-app "PROM-06"
scenario redgate
jq '.check_runs |= map(if .name == "Pipelines as Code CI / itsm-" then .conclusion = "failure" else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
expect_refusal red-gate "itsm (failure).*PROM-03"
scenario missinggate
jq '.check_runs |= map(select(.name != "Pipelines as Code CI / sbom-"))' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
expect_refusal missing-gate "sbom (missing)"
scenario retest   # an older red sast and a newer green one: the newest counts
jq '.check_runs += [{name: "Pipelines as Code CI / sast-", status: "completed", conclusion: "failure", started_at: "2026-10-27T09:00:00Z"}]' \
  "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
run_step release.sh; (( rc == 0 )) || { echo "FAIL: a retested-green gate still refused: $(cat "$FX/w/reason")"; fail=1; }
scenario retest-red   # a newer red sast after an older green one: still red
jq '.check_runs += [{name: "Pipelines as Code CI / sast-", status: "completed", conclusion: "failure", started_at: "2026-10-27T11:00:00Z"}]' \
  "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
expect_refusal retest-red "sast (failure)"
scenario running   # a gate still running is not green
jq '.check_runs |= map(if .name == "Pipelines as Code CI / qa-" or .name == "Pipelines as Code CI / values-" then .status = "in_progress" | .conclusion = null else . end)' \
  "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
GATE_WAIT_SECONDS=0 expect_refusal running "still running on 1111111 after 0s: values (in_progress)"
scenario running-then-green   # the fan-in's own gate is still in progress at first, then green: waited for, not refused
jq '.check_runs |= map(if .name == "Pipelines as Code CI / sbom-" then .status = "in_progress" | .conclusion = null else . end)' \
  "$FX/checks.json" > "$FX/checks.first.json"
run_step release.sh
if (( rc != 0 )) || ! grep -q 'waiting for sbom (in_progress)' "$FX/out" || [[ ! -f "$FX/w/release.env" ]]; then
  echo "FAIL: running-then-green: rc=$rc reason='$(cat "$FX/w/reason" 2>/dev/null)'"; tail -3 "$FX/out"; fail=1
fi
scenario notgitops; REPO_URL=https://github.com/jfillman/boarding-api expect_refusal not-gitops "not a gitops-<app>"
scenario notrelease; echo '[{"filename":"README.md"}]' > "$FX/files.json"
expect_refusal not-release "not a release PR"

# --- CG-4: n/a (change-aware release gates, spec section 6.3). A gate that does not apply to the PR head's change kind has a green
# check that judged nothing: PROM-03 logs it and snapshots it into the promotion attestation as n/a, never as a pass. The kind is
# glidepath-api's stored classification (GET); with no answer nothing is n/a.
classified() { # kind fileClasses-json [renderCheck]: glidepath-api's stored classification of the PR head
  jq -n --arg k "$1" --argjson fc "$2" --arg rc "${3:-none}" --arg sha "$SHA" \
    '{head: $sha, kind: $k, renderCheck: $rc, envs: [{cluster: "hangar-prod", env: "prod", kind: $k, fileClasses: $fc}]}' > "$FX/classification.json"
}
gates_of() { ( source "$FX/w/release.env"; printf '%s' "$GATES" ); }
# a hand config change (replicas) that edits release.yaml: the content gates and values are n/a, the integrity and process gates ran.
scenario na-config; classified config '["manifest"]'; run_step release.sh
if (( rc != 0 )); then echo "FAIL: na-config: refused: $(cat "$FX/w/reason" 2>/dev/null)"; fail=1
else
  g="$(gates_of)"
  [[ "$g" == *sast=n/a* && "$g" == *image-scan=n/a* && "$g" == *sbom=n/a* && "$g" == *values=n/a* ]] || { echo "FAIL: na-config: the gates that did not apply are not n/a: $g"; fail=1; }
  [[ "$g" == *provenance=success* && "$g" == *policy-validation=success* && "$g" == *itsm=success* && "$g" == *agent-gates=success* ]] \
    || { echo "FAIL: na-config: the gates that applied are not success: $g"; fail=1; }
  [[ "$g" != *sast=success* && "$g" != *values=success* ]] || { echo "FAIL: na-config: an n/a gate is also shown as a pass: $g"; fail=1; }
  grep -q 'n/a for it: .*sast' "$FX/out" && grep -q 'promoting .*gates: .*sast=n/a' "$FX/out" || { echo "FAIL: na-config: the log does not say gate=n/a: $(grep -E 'change kind|promoting' "$FX/out")"; fail=1; }
fi
# the values gate applies to a config change that touches a values file: success, not n/a.
scenario na-values; classified config '["values"]'; run_step release.sh
g="$(gates_of 2>/dev/null)"; [[ "$g" == *values=success* && "$g" == *sast=n/a* ]] || { echo "FAIL: na-values: values must still be judged when a values file changed: $g"; fail=1; }
# a rollback and an image release: every gate was judged. Nothing is n/a (the content gates of a rollback run as advisory).
for k in image-release rollback; do
  scenario "na-$k"; classified "$k" '["values"]'; run_step release.sh
  g="$(gates_of 2>/dev/null)"; [[ -n "$g" && "$g" != *n/a* ]] || { echo "FAIL: na-$k: nothing is n/a for a $k: $g"; fail=1; }
done
# a config change that needs a render check is judged as an image release (the render backstop is not built): nothing n/a.
scenario na-render; classified config '["manifest"]' required; run_step release.sh
g="$(gates_of 2>/dev/null)"; [[ -n "$g" && "$g" != *n/a* ]] || { echo "FAIL: na-render: a config change needing a render is an image release: $g"; fail=1; }
# fail closed: glidepath-api does not answer (no classification route, an error, a classification of another head, no token): no n/a.
scenario na-down; rm -f "$FX/classification.json"; run_step release.sh
g="$(gates_of 2>/dev/null)"; [[ -n "$g" && "$g" != *n/a* ]] || { echo "FAIL: na-down: no answer must mean no n/a: $g"; fail=1; }
grep -q 'no gate is shown as n/a' "$FX/out" || { echo "FAIL: na-down: the log does not say why nothing is n/a"; fail=1; }
scenario na-other-head; classified config '["manifest"]'; jq '.head = "2222222222222222222222222222222222222222"' "$FX/classification.json" > "$FX/x" && mv "$FX/x" "$FX/classification.json"; run_step release.sh
g="$(gates_of 2>/dev/null)"; [[ -n "$g" && "$g" != *n/a* ]] || { echo "FAIL: na-other-head: another head's classification must not count: $g"; fail=1; }
scenario na-no-token; classified config '["manifest"]'; NA_TOKEN_PATH=/nonexistent run_step release.sh
g="$(gates_of 2>/dev/null)"; [[ -n "$g" && "$g" != *n/a* ]] || { echo "FAIL: na-no-token: no token must mean no n/a: $g"; fail=1; }
# negative: n/a is only ever for a green (or never-posted) check. A red check of a gate the matrix calls n/a still refuses, and a
# gate that applies and has no check is still refused.
scenario na-red; classified config '["manifest"]'
jq '.check_runs |= map(if .name == "Pipelines as Code CI / sast-" then .conclusion = "failure" else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
expect_refusal na-red "sast (failure).*PROM-03"
scenario na-applicable-missing; classified config '["manifest"]'
jq '.check_runs |= map(select(.name != "Pipelines as Code CI / provenance-"))' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
expect_refusal na-applicable-missing "provenance (missing)"

# --- releaseGuardrailOverridesByApp: image-scan red on every scenario here ------------------------------------------
app_scenario() { # name app: a promotable release of <app> with image-scan red
  scenario "$1"
  yq -i ".release.image.repository = \"ghcr.io/riley-roooo/$2\" | .release.image.source = \"ghcr.io/jfillman/$2\"" "$FX/release.yaml"
  jq '.check_runs |= map(if .name == "Pipelines as Code CI / image-scan-" then .conclusion = "failure" else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
}
app_scenario perapp-backstage backstage
REPO_URL=https://github.com/jfillman/gitops-backstage run_step release-perapp.sh
if (( rc != 0 )) || [[ ! -f "$FX/w/release.env" ]]; then
  echo "FAIL: perapp-backstage: image-scan is advisory for backstage but PROM-03 refused: $(cat "$FX/w/reason" 2>/dev/null)"; tail -3 "$FX/out"; fail=1
else
  ( source "$FX/w/release.env"; [[ "$PACKAGE" == backstage && "$GATES" == *sbom=success* && "$GATES" != *image-scan* ]] \
      || { echo "FAIL: perapp-backstage release.env: $(cat "$FX/w/release.env")"; exit 1; } ) || fail=1
  grep -q 'advisory for backstage (catalog releaseGuardrailOverridesByApp), not required: image-scan' "$FX/out" \
    || { echo "FAIL: perapp-backstage does not say image-scan is advisory"; fail=1; }
fi
app_scenario perapp-other boarding-api
run_step release-perapp.sh
if (( rc == 0 )) || ! grep -q 'image-scan (failure).*PROM-03' "$FX/w/reason" 2>/dev/null; then
  echo "FAIL: perapp-other: image-scan red must still refuse boarding-api: rc=$rc reason='$(cat "$FX/w/reason" 2>/dev/null)'"; fail=1
fi
app_scenario perapp-default backstage   # the chart default render: backstage is held like any app
REPO_URL=https://github.com/jfillman/gitops-backstage expect_refusal perapp-default "image-scan (failure).*PROM-03"
app_scenario perapp-sbom-red backstage  # only the listed gate is advisory for backstage
jq '.check_runs |= map(if .name == "Pipelines as Code CI / sbom-" then .conclusion = "failure" else . end)' "$FX/checks.json" > "$FX/x" && mv "$FX/x" "$FX/checks.json"
REPO_URL=https://github.com/jfillman/gitops-backstage run_step release-perapp.sh
if (( rc == 0 )) || ! grep -q 'sbom (failure)' "$FX/w/reason" 2>/dev/null || grep -q 'image-scan' "$FX/w/reason"; then
  echo "FAIL: perapp-sbom-red: want a refusal for sbom only: rc=$rc reason='$(cat "$FX/w/reason" 2>/dev/null)'"; fail=1
fi

# --- copy (promote-image) -----------------------------------------------------------------------------------------
copy_fixture() { # scenario name + conclusion [failed step]
  scenario "$1"
  printf 'SOURCE=%q\nPACKAGE=boarding-api\nTAG=2.0.5-832e475\nDIGEST=%q\nRELEASE_ID=r1\nPULL_REQUEST=x\nGATES=sast=success\n' \
    "ghcr.io/jfillman/boarding-api@$D" "$D" > "$FX/w/release.env"
  jq -n --arg c "$2" '{workflow_runs: [{display_title: "promote boarding-api someone-else", status: "completed", conclusion: "success", html_url: "u0", jobs_url: "https://api.github.com/j0"},
                                       {display_title: "promote boarding-api promote-run-abc", status: "completed", conclusion: $c, html_url: "https://run/1", jobs_url: "https://api.github.com/jobs/1"}]}' > "$FX/runs.json"
  jq -n --arg s "${3:-}" '{jobs: [{steps: [{name: "Install oras", conclusion: "success"}, {name: $s, conclusion: "failure"}]}]}' > "$FX/jobs.json"
  mkdir -p "$FX/dc"; echo '{}' > "$FX/dc/config.json"
  b="sha256-${D#sha256:}"
  echo "$D" > "$FX/oras-ghcr.io_riley-roooo_boarding-api_2.0.5-832e475"
  echo x > "$FX/oras-ghcr.io_riley-roooo_boarding-api_${b}.sig"; echo x > "$FX/oras-ghcr.io_riley-roooo_boarding-api_${b}.att"
  att() { jq -nc --arg r "$1" '{payload: ({predicate: {requestId: $r}} | tojson | @base64)}'; }
  { att older-request; att "${4:-promote-run-abc}"; } > "$FX/cosign.out"
}
run_copy() {
  sed -e "s#/var/run/secrets/flight-read#$FX/dc#g" "$work/copy.sh" > "$work/copy-run.sh"
  ( export PATH="$work/bin:$PATH" PROMOTE_WORK="$FX/w" PROMOTER_TOKEN_FILE="$work/sa-token" REQUEST_ID=promote-run-abc
    source "$work/copy.env"; bash "$work/copy-run.sh" ) > "$FX/out" 2>&1
  rc=$?
}
# --- the broker call retries a transient failure (I-54): 3 attempts, 5xx or connection error only ---------------------
broker_case() { # name expected-rc expected-calls "seq lines..."
  copy_fixture "$1" success; printf '%s\n' "${@:4}" > "$FX/broker-seq"
  PROMOTER_BACKOFF_SECONDS=0 run_copy
  n="$(wc -l < "$FX/broker-n" 2>/dev/null || echo 0)"
  want_ok=0; [[ "$2" == 0 ]] && want_ok=1
  if (( want_ok && rc != 0 )) || (( ! want_ok && rc == 0 )) || (( n != $3 )); then
    echo "FAIL: $1: rc=$rc broker calls=$n (want promote-ok=$want_ok, calls $3) reason=$(cat "$FX/w/reason" 2>/dev/null)"; fail=1
  fi
}
broker_case broker-flaky 0 3 conn 503 200
broker_case broker-down 1 3 conn
grep -q 'after 3 attempts' "$FX/w/reason" || { echo "FAIL: broker-down: reason is '$(cat "$FX/w/reason")'"; fail=1; }
broker_case broker-5xx 1 3 502
broker_case broker-4xx 1 1 403
grep -q 'refused a dispatch token' "$FX/w/reason" || { echo "FAIL: broker-4xx: reason is '$(cat "$FX/w/reason")'"; fail=1; }

copy_fixture copy-ok success; run_copy
if (( rc != 0 )) || [[ "$(cat "$FX/w/flight-ref" 2>/dev/null)" != "ghcr.io/riley-roooo/boarding-api@$D" ]]; then
  echo "FAIL: copy happy path: rc=$rc reason=$(cat "$FX/w/reason" 2>/dev/null)"; tail -5 "$FX/out"; fail=1
fi
grep dispatches "$FX/calls" | grep -qF '"request-id":"promote-run-abc"' || { echo "FAIL: dispatch inputs: $(grep dispatches "$FX/calls")"; fail=1; }
copy_fixture copy-red failure "Check the source is signed and attested"; run_copy
(( rc != 0 )) && grep -q 'failure at "Check the source is signed and attested": https://run/1' "$FX/w/reason" \
  || { echo "FAIL: red workflow reason: rc=$rc $(cat "$FX/w/reason" 2>/dev/null)"; fail=1; }
copy_fixture copy-foreign-att success "" another-request; run_copy
(( rc != 0 )) && grep -q "none is this request's" "$FX/w/reason" || { echo "FAIL: another request's attestation accepted: rc=$rc $(cat "$FX/w/reason" 2>/dev/null)"; fail=1; }
copy_fixture copy-wrong-digest success; echo "sha256:$(printf '0%.0s' {1..64})" > "$FX/oras-ghcr.io_riley-roooo_boarding-api_2.0.5-832e475"; run_copy
(( rc != 0 )) && grep -q "not $D" "$FX/w/reason" || { echo "FAIL: a wrong Flight digest accepted: rc=$rc $(cat "$FX/w/reason" 2>/dev/null)"; fail=1; }
copy_fixture copy-skip success; echo "refused earlier" > "$FX/w/reason"; run_copy
(( rc == 0 )) && ! grep -q dispatches "$FX/calls" 2>/dev/null || { echo "FAIL: copy ran after a refusal"; fail=1; }

# --- report -------------------------------------------------------------------------------------------------------
scenario report-ok; printf 'OWNER=jfillman\nREPO=gitops-boarding-api\nHEAD_SHA=%s\n' "$SHA" > "$FX/w/repo.env"; echo 42 > "$FX/w/check-id"
echo "ghcr.io/riley-roooo/boarding-api@$D" > "$FX/w/flight-ref"; printf 'GATES=sast=success\n' > "$FX/w/release.env"
run_step report.sh
(( rc == 0 )) && grep 'PATCH .*/check-runs/42' "$FX/calls" | grep -q '"conclusion":"success"' || { echo "FAIL: report success: rc=$rc $(grep PATCH "$FX/calls")"; fail=1; }
[[ "$(cat "$work/res-outcome")" == success ]] || { echo "FAIL: outcome result"; fail=1; }
grep 'POST .*/issues/7/comments' "$FX/calls" | grep -q '<!-- glidepath:gate:image-promotion -->\\n### ✅ `image-promotion` passed' \
  || { echo "FAIL: report success: no new PR comment with the gate marker: $(grep comments "$FX/calls")"; fail=1; }
scenario report-red; printf 'OWNER=jfillman\nREPO=gitops-boarding-api\nHEAD_SHA=%s\n' "$SHA" > "$FX/w/repo.env"
echo "required gates are not green" > "$FX/w/reason"
echo '[{"id":5,"body":"<!-- glidepath:gate:sbom -->\nx"},{"id":9,"body":"<!-- glidepath:gate:image-promotion -->\nold"}]' > "$FX/comments.json"
run_step report.sh   # no check-id yet (refused before opening): report opens one, then concludes it
(( rc != 0 )) && grep 'PATCH .*/check-runs/42' "$FX/calls" | grep -q '"conclusion":"failure"' \
  && grep -q 'POST .*/check-runs' "$FX/calls" || { echo "FAIL: report failure: rc=$rc $(cat "$FX/calls")"; fail=1; }
grep 'PATCH .*/issues/comments/9' "$FX/calls" | grep -q '### ❌ `image-promotion` failed.*Why:\*\* required gates are not green' \
  && ! grep -q 'POST .*/issues/7/comments' "$FX/calls" \
  || { echo "FAIL: report failure: the earlier image-promotion comment was not edited in place: $(grep comments "$FX/calls")"; fail=1; }
grep 'PATCH .*/issues/comments/9' "$FX/calls" | grep -qF 'comment `/retest <gate>-` for any gate (for example `/retest sbom-`). Merging' \
  || { echo "FAIL: report failure, fan-out: the retry advice changed: $(grep comments/9 "$FX/calls")"; fail=1; }
scenario report-red-orchestrated; printf 'OWNER=jfillman\nREPO=gitops-boarding-api\nHEAD_SHA=%s\n' "$SHA" > "$FX/w/repo.env"
echo "required gates are not green" > "$FX/w/reason"; echo '[]' > "$FX/comments.json"; echo '{}' > "$FX/gates-file"
run_step report.sh
grep 'POST .*/issues/7/comments' "$FX/calls" | grep -qF 'comment `/retest gates-`. Merging' && ! grep -q '/retest sbom-' "$FX/calls" \
  || { echo "FAIL: report failure, orchestrated: no /retest gates- advice: rc=$rc $(grep comments "$FX/calls")"; fail=1; }

[[ $fail == 0 ]] && echo ok
exit $fail
