#!/usr/bin/env bash
# I-94: the clearance gate registers CI's settled state, not the `pending` of the gates that started with it, and says why
# when it cannot. Runs clearance-gate-fetch's real wait-checks step against stub curl, kubectl and sleep (GitHub's check runs
# answered per poll from fixture files), then the decide task's real change-request block (the ingest step's second Python
# program) on what the wait left, then the real register step against a stub Clearance, and holds:
#   - wait, then pass: a check in progress at the first read and completed at the next gives checks.ci = pass
#   - timeout: a check still open at the wait's limit gives checks.ci = pending, and the wait says timeout
#   - OPS-7: two stall reasons end the wait early, stalled: a started (in_progress) check showing no change for the stall window
#     (a change in its output resets it); or every open check queued, none in progress, for the window (a concurrency limit this
#     gate itself holds). A queued check that starts before the window ends does not stall
#   - the run's tasks timeout caps the wait (a repo on an older, shorter .tekton file never times out red)
#   - this gate's own check runs and image-promotion's (the fan-in starts it after the gates) are never waited for, nor counted
#   - orchestrated mode (gate orchestration GO-3): the gates- run's own check "<PaC application name> / gates-" stays in_progress
#     until run-gates ends, and this gate is one of its children, so it is not waited for either, nor counted, under any PaC
#     application name; by exact name only (another open gate is still waited for, as is a differently named gates- check)
#   - the PR comment states each escalation reason in plain words ("raised to tier 2: ci was failing when the gate ran (...)")
#   - OPS-7 (glidepath#335): the register step registers only after a wait that ended complete; stalled, timeout, incomplete
#     (and no recorded wait) register nothing, write no join, fail the check and name the checks still pending with the
#     `/retest clearance-gate-` instruction; the report step then exits 1
# Needs helm, yq, jq, python3 + pyyaml. Usage: charts/glidepath-catalog/tests/clearance_gate_checks_wait_test.sh
set -u
cd "$(dirname "$0")/../../.."
PROTECTION_LIB="$(cat charts/glidepath-catalog/files/lib/protection.sh)"; export PROTECTION_LIB
fail=0
d="$(mktemp -d)"
trap '[[ -n "${KEEP:-}" ]] || rm -rf "$d"' EXIT
expect() { # <name> <got> <want>
  if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fail=1; fi
}
render() { helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml --show-only "templates/tasks/$1.yaml"; }
render clearance-gate-fetch > "$d/ftask.yaml" || { echo "FAIL: render clearance-gate-fetch"; exit 1; }
render clearance-gate > "$d/task.yaml" || { echo "FAIL: render clearance-gate"; exit 1; }
sstep() { yq ".spec.steps[] | select(.name == \"$2\") | .script" "$1"; }

mkdir -p "$d/bin" "$d/lib"
echo 'github_app_installation_token() { echo tok; }' > "$d/lib/github-app.sh"
# curl: the n-th read of the check runs answers $FX/checks.<n>.json, or the last one there is.
cat > "$d/bin/curl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"/check-runs?"*"&page="[2-9]*|*"/check-runs?"*"&page=1"[0-9]*)   # a later page: $FX/page2.json, or none
    [[ -f "$FX/page2.fail" ]] && exit 22
    if [[ -f "$FX/pages.full" ]]; then cat "$FX/checks.1.json"
    elif [[ "$*" == *"&page=2" && -f "$FX/page2.json" ]]; then cat "$FX/page2.json"; else echo '{"check_runs":[]}'; fi ;;
  */check-runs*)
    n=$(( $(cat "$FX/polls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FX/polls"
    while (( n > 1 )) && [[ ! -f "$FX/checks.$n.json" ]]; do n=$(( n - 1 )); done
    cat "$FX/checks.$n.json" ;;
  *) exit 22 ;;
esac
STUB
cat > "$d/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
# as in a pod: --request-timeout makes kubectl ignore the in-cluster config
[[ " $* " != *" --request-timeout"* ]] || { echo "The connection to the server localhost:8080 was refused" >&2; exit 1; }
[[ -f "$FX/pipelinerun.json" ]] && cat "$FX/pipelinerun.json" || exit 1
STUB
cat > "$d/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "$1" >> "$FX/sleeps"
STUB
# The step bounds the token helper with coreutils timeout (the toolbox has it). Where this runs without one (macOS), a stand-in that
# kills the command's process group at the same deadline, as coreutils timeout signals its whole group.
if ! command -v timeout >/dev/null 2>&1; then
  cat > "$d/bin/timeout" <<'STUB'
#!/usr/bin/env bash
[[ "$1" == -k ]] && shift 2
exec perl -e '$t = shift; $pid = fork; if (!$pid) { setpgrp(0, 0); exec @ARGV } $SIG{ALRM} = sub { kill "KILL", -$pid; exit 124 }; alarm $t; waitpid($pid, 0); exit($? >> 8)' "$@"
STUB
fi
chmod +x "$d/bin/"*
sstep "$d/ftask.yaml" wait-checks > "$d/wait.tpl"
[[ -s "$d/wait.tpl" ]] || { echo "FAIL: no wait-checks step rendered"; exit 1; }

cr() { # <gate> <status> [conclusion] [output summary]: one check run named as Pipelines-as-Code names a gate's
  jq -nc --arg g "$1" --arg s "$2" --arg c "${3:-}" --arg o "${4:-}" '{name: ("Glidepath / " + $g + "-"), status: $s, conclusion: (if $c == "" then null else $c end)}
    + (if $s == "queued" then {} else {started_at: "2026-01-01T00:00:00Z"} end) + (if $o == "" then {} else {output: {title: "running", summary: $o}} end)'
}
answer() { # <n> <check run>...: the n-th read of the check runs
  local n="$1"; shift
  printf '%s\n' "$@" | jq -s '{check_runs: .}' > "$FX/checks.$n.json"
}
scenario() { # <name> <check run>...: what the fetch step left (meta.json with the check runs it read, a plan)
  FX="$d/$1"; shift; export FX; mkdir -p "$FX/w"
  printf '%s\n' "$@" | jq -s '{owner: "o", repo: "gitops-shop", pr: 7, head: ("a" * 40), base: ("b" * 40), author: "dana",
    files: [{filename: "hangar-prod/prod/release.yaml", status: "modified", additions: 1, deletions: 1}], looksAgent: false,
    provenance: null, checkRuns: ., policyCommit: ""}' > "$FX/w/meta.json"
  echo "hangar-prod|prod|default|true" > "$FX/w/plan.txt"
  # A run started now with the onboarding template's 30m budget: the configured limit stands unless a scenario says otherwise.
  jq -n --arg s "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{spec: {timeouts: {tasks: "30m0s"}}, status: {startTime: $s}}' > "$FX/pipelinerun.json"
}
wait_step() { # [VAR=value ...]: runs wait-checks on $FX/w
  sed "s#/work#$FX/w#g" "$d/wait.tpl" > "$FX/wait.sh"
  env PATH="$d/bin:$PATH" PLATFORM_LIB="$d/lib" PHASE=fetch PIPELINE_RUN=clearance-gate-abc NAMESPACE=app-shop-cicd \
    CLEARANCE_URL=http://clearance WAIT_INTERVAL=15 WAIT_TIMEOUT=1200 WAIT_STALL=120 WAIT_RESERVE=360 GATE_APPLICABILITY=run \
    "$@" bash "$FX/wait.sh" > "$FX/wait.log" 2>&1
  echo $? > "$FX/wait.rc"
}
# The decide task's change request: the ingest step's second Python program, on the published meta.json and one rendered environment.
sstep "$d/task.yaml" ingest | awk '/^import glob, hashlib, json, os, re, sys, yaml$/ {p=1} p && /^PY$/ {exit} p {print}' > "$d/decide.tpl"
grep -q 'checks-detail.json' "$d/decide.tpl" || { echo "FAIL: could not extract the change-request block of the ingest step"; exit 1; }
decide() { # runs the change-request block on $FX/w; leaves $FX/w/eval/x/change.json and $FX/w/checks-detail.json
  mkdir -p "$FX/w/eval/x"; printf 'hangar-prod\nprod\n' > "$FX/w/eval/x/env"
  printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata: {name: shop, namespace: app-shop-prod}\nspec: {template: {spec: {containers: [{name: app, image: "ghcr.io/o/shop:%s"}]}}}\n' 2 > "$FX/w/eval/x/head.yaml"
  sed 's/shop:2/shop:1/' "$FX/w/eval/x/head.yaml" > "$FX/w/eval/x/base.yaml"
  sed "s#/work#$FX/w#g" "$d/decide.tpl" > "$FX/decide.py"
  APP_NAME=shop python3 "$FX/decide.py" > "$FX/decide.log" 2>&1 || { echo "FAIL $(basename "$FX"): decide block failed"; cat "$FX/decide.log"; fail=1; }
}
ci() { jq -r .checks.ci "$FX/w/eval/x/change.json" 2>/dev/null; }
waitout() { jq -r .checksWait.outcome "$FX/w/meta.json"; }

# ---- wait, then pass: sbom is in progress when the fetch step reads, and done at the next read.
scenario wait-pass "$(cr clearance-gate in_progress)" "$(cr values completed success)" "$(cr sbom in_progress)"
answer 1 "$(cr clearance-gate in_progress)" "$(cr values completed success)" "$(cr sbom completed success)"
wait_step
expect "wait-pass: the step exits 0" "$(cat "$FX/wait.rc")" 0
expect "wait-pass: the wait ends complete" "$(waitout)" complete
expect "wait-pass: one re-read of the check runs" "$(cat "$FX/polls")" 1
expect "wait-pass: the published check runs are the last read" "$(jq -r '.checkRuns[] | select(.name == "Glidepath / sbom-") | .status' "$FX/w/meta.json")" completed
decide
expect "wait-pass: checks.ci = pass" "$(ci)" pass
expect "wait-pass: nothing open in the detail" "$(jq -c .open "$FX/w/checks-detail.json")" '[]'

# ---- the same PR without the wait (what the gate did before I-94): pending.
scenario no-wait "$(cr clearance-gate in_progress)" "$(cr values completed success)" "$(cr sbom in_progress)"
decide
expect "no-wait: checks.ci = pending" "$(ci)" pending

# ---- timeout: sbom never finishes within the wait's limit.
scenario timeout "$(cr clearance-gate in_progress)" "$(cr sbom in_progress)"
answer 1 "$(cr clearance-gate in_progress)" "$(cr sbom in_progress)"
wait_step WAIT_TIMEOUT=60
expect "timeout: the step exits 0 (the register step decides)" "$(cat "$FX/wait.rc")" 0
expect "timeout: the wait ends timeout" "$(waitout)" timeout
expect "timeout: it slept up to the limit, not past it" "$(awk '{s+=$1} END {print s}' "$FX/sleeps")" 60
expect "timeout: the open check is named" "$(jq -r '.checksWait.open | map(.name) | join(",")' "$FX/w/meta.json")" "Glidepath / sbom-"
decide
expect "timeout: checks.ci = pending" "$(ci)" pending
expect "timeout: the detail names the open check" "$(jq -r '.open | join(",")' "$FX/w/checks-detail.json")" "Glidepath / sbom-"
expect "timeout: the detail carries the wait" "$(jq -r .wait.outcome "$FX/w/checks-detail.json")" timeout

# ---- a failure is a settled state too: fail, not pending.
scenario failed "$(cr sbom in_progress)"
answer 1 "$(cr sbom completed failure)"
wait_step
decide
expect "failed: checks.ci = fail" "$(ci)" fail
expect "failed: the detail names it" "$(jq -r '.failed | join(",")' "$FX/w/checks-detail.json")" "Glidepath / sbom-"

# ---- OPS-7: queued only (a concurrency limit of 1: they wait for the slot this gate holds), none started, for the stall window:
# the wait ends stalled early (the register step does not register it).
scenario queued "$(cr clearance-gate in_progress)" "$(cr sbom queued)" "$(cr values queued)"
answer 1 "$(cr clearance-gate in_progress)" "$(cr sbom queued)" "$(cr values queued)"
wait_step WAIT_STALL=45 WAIT_TIMEOUT=120
expect "queued: all queued for the stall window ends the wait stalled" "$(waitout)" stalled
# 45s, or one 15s read more when the step's wall clock ticked a second between its first look and the window's start
expect "queued: it stopped at the stall window, well before the limit (120s)" "$(awk '{s+=$1} END {print (s >= 45 && s <= 60) ? "ok" : s}' "$FX/sleeps")" ok
expect "queued: the detail names the reason and the queued checks" "$(jq -r .checksWait.detail "$FX/w/meta.json")" "every open check was queued, none started, for 45s (a concurrency limit holding them behind this run): Glidepath / sbom-, Glidepath / values-"
expect "queued: both queued checks are named open" "$(jq -r '.checksWait.open | map(.name) | join(",")' "$FX/w/meta.json")" "Glidepath / sbom-,Glidepath / values-"
decide
expect "queued: checks.ci = pending" "$(ci)" pending
# stall 0 never stops early, queued or not: the wait runs to its limit
scenario queued-stall0 "$(cr sbom queued)"; answer 1 "$(cr sbom queued)"
wait_step WAIT_STALL=0 WAIT_TIMEOUT=120
expect "queued-stall0: ends timeout, not stalled" "$(waitout)" timeout
# queued, then one starts (slot freed) before the window ends: the window restarts, and the wait completes
# (reads are 15s apart: read 3 is at 45s, the stall window)
scenario queued-starts "$(cr sbom queued)" "$(cr values queued)"
answer 1 "$(cr sbom queued)" "$(cr values queued)"
answer 3 "$(cr sbom in_progress)" "$(cr values queued)"
answer 4 "$(cr sbom completed success)" "$(cr values queued)"
answer 5 "$(cr sbom completed success)" "$(cr values in_progress)"
answer 7 "$(cr sbom completed success)" "$(cr values completed success)"
wait_step WAIT_STALL=45
expect "queued-starts: a queued check that starts before the window ends does not stall: complete" "$(waitout)" complete
decide
expect "queued-starts: checks.ci = pass" "$(ci)" pass

# ---- stalled: a started check that shows no change for the stall window ends the wait early.
scenario stalled "$(cr clearance-gate in_progress)" "$(cr sbom in_progress "" "step 1")" "$(cr values queued)"
answer 1 "$(cr clearance-gate in_progress)" "$(cr sbom in_progress "" "step 1")" "$(cr values queued)"
wait_step WAIT_STALL=45
expect "stalled: the wait ends stalled" "$(waitout)" stalled
# The window starts at the first re-read (the fetch step's read carries no output to compare): 15s, then 45s with no change.
expect "stalled: it stopped at the stall window, well before the timeout" "$(awk '{s+=$1} END {print s}' "$FX/sleeps")" 60
expect "stalled: the detail names the started check, not the queued one" "$(jq -r .checksWait.detail "$FX/w/meta.json")" "a started check showed no change for 45s: Glidepath / sbom-"
expect "stalled: every open check is named" "$(jq -r '.checksWait.open | map(.name) | join(",")' "$FX/w/meta.json")" "Glidepath / sbom-,Glidepath / values-"
expect "stalled: the published check runs carry no progress fingerprint" "$(jq '[.checkRuns[] | has("seen")] | any' "$FX/w/meta.json")" false
decide
expect "stalled: checks.ci = pending" "$(ci)" pending
# a started check whose output changes is progressing: the window starts again at each change
scenario progress "$(cr sbom in_progress "" "step 1")"
answer 1 "$(cr sbom in_progress "" "step 1")"
answer 3 "$(cr sbom in_progress "" "step 2 of 3")"
answer 5 "$(cr sbom in_progress "" "step 3 of 3, nearly")"
answer 7 "$(cr sbom completed success)"
wait_step WAIT_STALL=45
expect "progress: a changing output is not a stall; complete" "$(waitout)" complete

# ---- the run's tasks timeout caps the wait: started 12m ago with a 14m budget, a 6m reserve leaves nothing to wait.
scenario budget "$(cr sbom in_progress)"
answer 1 "$(cr sbom completed success)"
start="$(date -u -r $(( $(date -u +%s) - 720 )) +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$(( $(date -u +%s) - 720 ))" +%Y-%m-%dT%H:%M:%SZ)"
jq -n --arg s "${start}" '{spec: {timeouts: {tasks: "14m0s", finally: "4m0s", pipeline: "18m0s"}}, status: {startTime: $s}}' > "$FX/pipelinerun.json"
wait_step
expect "budget: the wait ends timeout at once" "$(waitout)" timeout
expect "budget: the limit is what the budget leaves (0)" "$(jq -r .checksWait.limit "$FX/w/meta.json")" 0
expect "budget: no sleep" "$([[ -f "$FX/sleeps" ]] && echo slept || echo none)" none
grep -q "the run's tasks timeout leaves" "$FX/wait.log" || { echo "FAIL budget: the cap is not reported"; fail=1; }
# a roomy budget does not cap the configured limit
scenario roomy "$(cr sbom in_progress)"
answer 1 "$(cr sbom completed success)"
jq -n --arg s "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{spec: {timeouts: {tasks: "30m0s"}}, status: {startTime: $s}}' > "$FX/pipelinerun.json"
wait_step
expect "roomy: complete" "$(waitout)" complete
expect "roomy: the configured limit stands" "$(jq -r .checksWait.limit "$FX/w/meta.json")" 1200
# a budget that cannot be read is not assumed long enough: no wait at all
scenario no-budget "$(cr sbom in_progress)"; rm -f "$FX/pipelinerun.json"
answer 1 "$(cr sbom completed success)"
wait_step
expect "no-budget: timeout at once" "$(waitout)" timeout
expect "no-budget: limit 0" "$(jq -r .checksWait.limit "$FX/w/meta.json")" 0
expect "no-budget: no poll" "$(cat "$FX/polls" 2>/dev/null || echo 0)" 0
grep -q "could not be read" "$FX/wait.log" || { echo "FAIL no-budget: not reported"; fail=1; }

# ---- a check waiting for approval has not started: it is not a started-check stall, and it completes before the queued window ends.
scenario waiting "$(cr sbom waiting)" "$(cr values queued)"
answer 1 "$(cr sbom waiting)" "$(cr values queued)"
answer 2 "$(cr sbom completed success)" "$(cr values completed success)"
wait_step WAIT_STALL=30
expect "waiting: not a stall, it completes" "$(waitout)" complete
decide
expect "waiting: checks.ci = pass" "$(ci)" pass
# stall 0 never cuts a wait short while a check is in progress
scenario stall0 "$(cr sbom in_progress)"
answer 2 "$(cr sbom completed success)"
wait_step WAIT_STALL=0
expect "stall0: completes, not stalled" "$(waitout)" complete
# every page is read: 100 completed runs on page one, a failed one on page two
many=(); for i in $(seq 1 100); do many+=("$(cr "g$i" completed success)"); done
scenario pages "${many[@]}"
answer 1 "${many[@]}"
printf '%s\n' "$(cr sbom completed failure)" | jq -s '{check_runs: .}' > "$FX/page2.json"
wait_step
expect "pages: complete" "$(waitout)" complete
expect "pages: 101 check runs read" "$(jq '.checkRuns | length' "$FX/w/meta.json")" 101
decide
expect "pages: checks.ci = fail (the failure on page two counts)" "$(ci)" fail
# a later page that cannot be read: the 100 in hand are not judged complete, the wait ends incomplete, ci=pending
scenario page-down "${many[@]}"; answer 1 "${many[@]}"; : > "$FX/page2.fail"
wait_step WAIT_TIMEOUT=30
expect "page-down: incomplete" "$(waitout)" incomplete
decide
expect "page-down: checks.ci = pending" "$(ci)" pending
# more than 10 pages: never a complete read
scenario page-cap "${many[@]}"; answer 1 "${many[@]}"; : > "$FX/pages.full"
wait_step WAIT_TIMEOUT=30
expect "page-cap: incomplete" "$(waitout)" incomplete
decide
expect "page-cap: checks.ci = pending" "$(ci)" pending
# no time left in the budget for the initial read of the other pages: no read, incomplete
scenario page-nobudget "${many[@]}"; answer 1 "${many[@]}"; rm -f "$FX/pipelinerun.json"
wait_step
expect "page-nobudget: incomplete" "$(waitout)" incomplete
expect "page-nobudget: no read" "$(cat "$FX/polls" 2>/dev/null || echo 0)" 0
# the refresh stays inside the limit: the last sleep reaching the limit ends the wait without another read
scenario edge "$(cr sbom in_progress)"
answer 1 "$(cr sbom in_progress)"
wait_step WAIT_TIMEOUT=30
expect "edge: timeout" "$(waitout)" timeout
expect "edge: two sleeps, one read (none at the limit)" "$(wc -l < "$FX/sleeps" | tr -d ' ')/$(cat "$FX/polls")" 2/1

# ---- not waited for, not counted: this gate's own runs and image-promotion's (downstream of the gates).
scenario excluded "$(cr clearance-gate in_progress)" "$(cr image-promotion in_progress)" "$(cr values completed success)" \
  "$(jq -nc '{name: "Pipelines as Code CI / clearance-gate-", status: "queued", conclusion: null}')"
wait_step
expect "excluded: complete without a read" "$(waitout)" complete
expect "excluded: no poll" "$(cat "$FX/polls" 2>/dev/null || echo 0)" 0
decide
expect "excluded: checks.ci = pass (image-promotion not counted)" "$(ci)" pass
expect "excluded: image-promotion is not in the detail" "$(jq -r .total "$FX/w/checks-detail.json")" 1

# ---- orchestrated mode: the gates- run's check is open for as long as this gate runs; it is neither waited for nor counted.
gates_cr() { jq -nc --arg n "$1" --arg s "$2" '{name: $n, status: $s, conclusion: null, started_at: "2026-01-01T00:00:00Z"}'; }
for app in Glidepath "Pipelines as Code CI"; do
  scenario "gates-${app// /_}" "$(cr clearance-gate in_progress)" "$(gates_cr "${app} / gates-" in_progress)" "$(cr values completed success)" "$(cr sbom completed success)"
  wait_step
  expect "gates-run ($app): the wait ends complete without a read" "$(waitout)/$(cat "$FX/polls" 2>/dev/null || echo 0)" complete/0
  decide
  expect "gates-run ($app): checks.ci = pass with its gates- check in_progress" "$(ci)" pass
  expect "gates-run ($app): the gates- check is not in the detail" "$(jq -c '.open' "$FX/w/checks-detail.json")" '[]'
done
# another gate still open is still waited for, beside the gates- check, which is not named as pending.
scenario gates-other "$(gates_cr "Glidepath / gates-" in_progress)" "$(cr values completed success)" "$(cr sbom in_progress)"
answer 1 "$(gates_cr "Glidepath / gates-" in_progress)" "$(cr values completed success)" "$(cr sbom completed success)"
wait_step
expect "gates-run + open sbom: waited for sbom (one re-read), then complete" "$(waitout)/$(cat "$FX/polls")" complete/1
expect "gates-run + open sbom: the wait names sbom, not gates-" "$(grep -c 'waiting for 1 check(s): Glidepath / sbom- (in_progress)' "$FX/wait.log")" 1
scenario gates-other-open "$(gates_cr "Glidepath / gates-" in_progress)" "$(cr values completed success)" "$(cr sbom in_progress)"
wait_step WAIT_TIMEOUT=30 WAIT_STALL=0
expect "gates-run + sbom open at the limit: timeout" "$(waitout)" timeout
decide
expect "gates-run + sbom open at the limit: checks.ci = pending" "$(ci)" pending
expect "gates-run + sbom open at the limit: only sbom is open" "$(jq -c '.open' "$FX/w/checks-detail.json")" '["Glidepath / sbom-"]'
# exact name only: a check that merely starts with gates-, or under another application name, is an ordinary check.
for n in "Glidepath / gates-extra" "Someone Else / gates-" "Glidepath / gates"; do
  scenario "gates-near" "$(cr values completed success)" "$(gates_cr "${n}" in_progress)"
  wait_step WAIT_TIMEOUT=30 WAIT_STALL=0
  expect "gates- near miss '${n}': still waited for (timeout)" "$(waitout)" timeout
done

# ---- nothing to register, no Clearance, not applicable: no wait.
scenario no-plan "$(cr sbom in_progress)"; : > "$FX/w/plan.txt"; wait_step
expect "no-plan: skipped" "$(waitout)" skipped
scenario no-clearance "$(cr sbom in_progress)"; wait_step CLEARANCE_URL=
expect "no-clearance: skipped" "$(waitout)" skipped
scenario na "$(cr sbom in_progress)"; wait_step GATE_APPLICABILITY=n/a
expect "n/a: meta.json untouched" "$(jq 'has("checksWait")' "$FX/w/meta.json")" false
scenario fetch-only "$(cr sbom in_progress)"; wait_step PHASE=decide
expect "another phase: meta.json untouched" "$(jq 'has("checksWait")' "$FX/w/meta.json")" false

# ---- a GitHub read that fails keeps the last read and still ends.
scenario gh-down "$(cr sbom in_progress)"
wait_step WAIT_TIMEOUT=30
expect "gh-down: exits 0" "$(cat "$FX/wait.rc")" 0
expect "gh-down: timeout" "$(waitout)" timeout

# ---- no token, and under a minute to the deadline: no re-mint (it retries for longer than a request), no read, the last read stands.
mkdir -p "$d/badlib"; echo 'github_app_installation_token() { return 1; }' > "$d/badlib/github-app.sh"
scenario no-token "$(cr sbom in_progress)"; answer 1 "$(cr sbom completed success)"
wait_step WAIT_TIMEOUT=45 PLATFORM_LIB="$d/badlib"
expect "no-token: timeout" "$(waitout)" timeout
expect "no-token: no read" "$(cat "$FX/polls" 2>/dev/null || echo 0)" 0

# ---- the token helper is bounded by the time left: it makes up to four 15s attempts, longer than the wait may have.
mint_lib() { # <dir> <body>: a github-app.sh whose helper counts its calls in $FX/mints and then does <body>
  mkdir -p "$1"; printf 'github_app_installation_token() { echo x >> "$FX/mints"; %s; }\n' "$2" > "$1/github-app.sh"
}
mints() { if [[ -f "$FX/mints" ]]; then wc -l < "$FX/mints" | tr -d ' '; else echo 0; fi; }
mint_lib "$d/slowlib" '/bin/sleep 8; echo tok'
# no time left (an unreadable budget: limit 0): no mint at all
scenario mint-none "$(cr sbom in_progress)"; rm -f "$FX/pipelinerun.json"
wait_step PLATFORM_LIB="$d/slowlib"
expect "mint-none: no mint with no time left" "$(mints)" 0
# a slow first mint is cut off at the limit (4s), not after the helper's own retries
scenario mint-slow "$(cr sbom in_progress)"; answer 1 "$(cr sbom completed success)"
t0=$(date +%s); wait_step WAIT_TIMEOUT=4 PLATFORM_LIB="$d/slowlib"; took=$(( $(date +%s) - t0 ))
expect "mint-slow: one mint" "$(mints)" 1
expect "mint-slow: cut off within the limit (took ${took}s, the helper sleeps 8s)" "$(( took <= 5 ? 1 : 0 ))" 1
expect "mint-slow: timeout, no read" "$(waitout)/$(cat "$FX/polls" 2>/dev/null || echo 0)" timeout/0
# the re-mint in a later read gets only what is left: the first mint fails at once, the second is slow; 18s limit, one 15s sleep
mint_lib "$d/flakylib" '[[ $(wc -l < "$FX/mints") -gt 1 ]] || return 1; /bin/sleep 8; echo tok'
scenario mint-again "$(cr sbom in_progress)"; answer 1 "$(cr sbom completed success)"
t0=$(date +%s); wait_step WAIT_TIMEOUT=18 PLATFORM_LIB="$d/flakylib"; took=$(( $(date +%s) - t0 ))
expect "mint-again: two mints" "$(mints)" 2
expect "mint-again: the re-mint is cut off at the 3s left (took ${took}s)" "$(( took <= 4 ? 1 : 0 ))" 1
expect "mint-again: timeout, no read" "$(waitout)/$(cat "$FX/polls" 2>/dev/null || echo 0)" timeout/0

# ---- the register step: the PR comment says each escalation reason in plain words, beside the table.
sstep "$d/task.yaml" register > "$d/register.tpl"
sstep "$d/task.yaml" report > "$d/report.tpl"
cat > "$d/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$FX/clearance-calls"
printf '%s\n200' "$(cat "$FX/clearance.json")"
STUB
chmod +x "$d/bin/curl"
reg() { # <scenario> <reasons json> <ci> <checks-detail json>: the report; non-zero when the register step failed (callers: || fail=1)
  FX="$d/reg-$1"; export FX; mkdir -p "$FX/w/eval/x" "$FX/secret"; echo tok > "$FX/secret/clearance-token"; echo plan > "$FX/w/plan.txt"
  rm -f "$FX/clearance-calls"
  jq -nc --arg ci "$3" '{cluster: "hangar-prod", env: "prod", pr: 7, linesChanged: 640, treeDigest: "t",
    checks: {ci: $ci, provenance: "not-agent", render: "ok", admission: "pass"}}' > "$FX/w/eval/x/change.json"
  echo "$4" > "$FX/w/checks-detail.json"
  # Clearance's answer: tier 0-1 cleared by policy, above that holding for people.
  jq -nc --argjson r "$2" '($r | map(.tier) | max) as $t | {id: "ch-1", state: (if $t <= 1 then "cleared" else "holding" end), tier: $t, tree_digest: "t", reasons: $r,
    requirement: {owner: 1, ownerGroup: "shop-owners", outside: 0, outsideGroups: []}, approvals: [], cleared_by: (if $t <= 1 then "policy" else null end), deny_reason: null}' > "$FX/clearance.json"
  sed -e "s|/work|$FX/w|g" -e "s|\$(results.outcome.path)|$FX/outcome|" -e "s|\$(results.findings-summary.path)|$FX/summary|" \
      -e "s|\$(results.change-ids.path)|$FX/ids|" -e "s|\$(results.joins.path)|$FX/joins|" -e "s|/var/run/secrets/clearance|$FX/secret|" \
      "$d/register.tpl" > "$FX/register.sh"
  PATH="$d/bin:$PATH" APP_NAME=shop CLEARANCE_URL=http://clearance TOWER_URL= PIPELINE_RUN= REPO_URL=https://github.com/o/gitops-shop \
    NAMESPACE=app-shop-cicd bash "$FX/register.sh" > "$FX/out" 2>&1
  local rc=$?
  cat "$FX/w/report.md"
  (( rc == 0 )) || { echo "FAIL reg-$1: register exited ${rc}: $(cat "$FX/out")" >&2; return 1; }
  sed "s|/work|$FX/w|g" "$d/report.tpl" > "$FX/report.sh"
  bash "$FX/report.sh" > "$FX/report.out" 2>&1; echo $? > "$FX/report.rc"
}
run_reg() { # <scenario> ...: reg, with $FX and $r set here (reg runs in a subshell)
  FX="$d/reg-$1"; export FX; r="$(reg "$@")" || fail=1
}
calls() { if [[ -f "$FX/clearance-calls" ]]; then wc -l < "$FX/clearance-calls" | tr -d ' '; else echo 0; fi; }
has() { # <name> <report> <text>
  if grep -qF -- "$3" <<<"$2"; then echo "ok   $1"; else echo "FAIL $1: the report lacks: $3"; echo "$2" | sed 's/^/    /'; fail=1; fi
}
checks_ci='[{"subject":"Deployment/app-shop-prod/shop","rule":"image-bump","tier":1},{"subject":"the checks","rule":"checks:ci","tier":2}]'
image_bump='[{"subject":"Deployment/app-shop-prod/shop","rule":"image-bump","tier":1}]'
complete='{"outcome":"complete","waited":30,"limit":1200}'

# ---- OPS-7: complete registers (one call to Clearance per environment), and the result carries the change id and the join.
run_reg complete "${image_bump}" pass "{\"ci\":\"pass\",\"total\":3,\"open\":[],\"failed\":[],\"wait\":${complete}}"
expect "complete: registered with Clearance" "$(calls)" 1
expect "complete: outcome cleared" "$(cat "$FX/outcome")" cleared
expect "complete: the change id is a result" "$(cat "$FX/ids")" ch-1
expect "complete: the join is written" "$(jq -r '.[0].id' "$FX/joins")" ch-1
expect "complete: the report step passes" "$(cat "$FX/report.rc")" 0

# ---- OPS-7: stalled, timeout, incomplete and no recorded wait register nothing and fail, naming what is pending and the /retest.
not_registered() { # <scenario> <checks-detail json> <text the reason must hold>
  run_reg "$1" "${checks_ci}" pending "$2"
  expect "$1: not registered with Clearance" "$(calls)" 0
  expect "$1: outcome fail" "$(cat "$FX/outcome")" fail
  expect "$1: no change id" "$(cat "$FX/ids")" ""
  expect "$1: no join" "$(cat "$FX/joins")" "[]"
  expect "$1: the check fails (report step exits 1)" "$(cat "$FX/report.rc")" 1
  has "$1: the comment says it was not registered" "$r" '`clearance-gate`: not registered, other checks have not finished'
  has "$1: the comment says why" "$r" "$3"
  has "$1: the comment says to /retest once they finish" "$r" 'Once they have finished, comment `/retest clearance-gate-` here'
  has "$1: the summary names the /retest" "$(cat "$FX/summary")" "comment /retest clearance-gate- once they finish"
  has "$1: the log names the /retest" "$(cat "$FX/report.out")" "Comment /retest clearance-gate- once they finish"
  [[ "$r" != *"| Environment | Tier |"* ]] && echo "ok   $1: no tier table (nothing was classified)" || { echo "FAIL $1: a tier table for an unregistered change"; fail=1; }
}
not_registered stalled '{"ci":"pending","total":2,"open":["Glidepath / sbom-","Glidepath / values-"],"failed":[],"wait":{"outcome":"stalled","detail":"a started check showed no change for 600s: Glidepath / sbom-","waited":600,"limit":1200}}' \
  "a started check showed no change for 600s: Glidepath / sbom-"
has "stalled: names every pending check" "$(cat "$d/reg-stalled/w/report.md")" '**Still pending (2):** `Glidepath / sbom-`, `Glidepath / values-`'
has "stalled: the summary names the pending checks" "$(cat "$d/reg-stalled/summary")" '(stalled): `Glidepath / sbom-`, `Glidepath / values-`'
not_registered timeout '{"ci":"pending","total":3,"open":["Glidepath / sbom-"],"failed":[],"wait":{"outcome":"timeout","waited":1200,"limit":1200}}' \
  "the gate waited 20m 0s, its limit, and they had not finished"
has "timeout: names the pending check" "$(cat "$d/reg-timeout/w/report.md")" '**Still pending (1):** `Glidepath / sbom-`'
not_registered incomplete '{"ci":"pending","total":100,"open":[],"failed":[],"wait":{"outcome":"incomplete","waited":30,"limit":1200}}' \
  "the check runs could not all be read from GitHub"
has "incomplete: says the pending set is not known" "$(cat "$d/reg-incomplete/w/report.md")" "**Still pending:** not known"
not_registered no-wait '{"ci":"pending","total":1,"open":["Glidepath / sbom-"],"failed":[]}' "the wait for the other checks did not record how it ended"
not_registered no-detail '{}' "the wait for the other checks did not record how it ended"

# ---- after a complete wait, the escalation reasons in plain words.
run_reg failed "${checks_ci}" fail "{\"ci\":\"fail\",\"total\":2,\"open\":[],\"failed\":[\"Glidepath / sbom-\"],\"wait\":${complete}}"
has "failed: names the failed check" "$r" 'raised to tier 2: ci was failing when the gate ran (`Glidepath / sbom-` failed)'
has "failed: the table is kept" "$r" "| | Environment | Tier | State | Admission | Why | Needs | Cleared by |"
has "failed: the Why column keeps the rule" "$r" "checks:ci (the checks)"
run_reg several '[{"subject":"the checks","rule":"checks:ci,render","tier":2},{"subject":"the diff","rule":"lines>500","tier":2}]' pending "{\"ci\":\"pending\",\"total\":0,\"open\":[],\"failed\":[],\"wait\":${complete}}"
has "several: one line per named check (ci)" "$r" "raised to tier 2: ci was pending when the gate ran (no other check run had reported on this commit)"
has "several: one line per named check (render)" "$r" 'raised to tier 2: render was `ok`, not ok'
has "several: the lines reason" "$r" "raised to tier 2: the diff changes 640 lines, more than the 500 a tier-1 change may"
run_reg tier3 '[{"subject":"Secret/app-shop-prod/db","rule":"kind:Secret","tier":3}]' pass "{\"wait\":${complete}}"
has "tier3: a kind" "$r" "raised to tier 3: Secret/app-shop-prod/db is a Secret, a kind the policy puts at tier 3"
run_reg cleared "${image_bump}" pass "{\"wait\":${complete}}"
[[ "$r" != *"Why it is above tier 1"* ]] && echo "ok   cleared: no reasons section at tier 1" || { echo "FAIL cleared: a tier-1 change got a reasons section"; fail=1; }

[ $fail -eq 0 ] && echo ok || exit 1
