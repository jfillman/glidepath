# files/lib/gate-orchestrator.sh: the functions of the gate-orchestrator Pipeline's three Tasks (plan, run-gates, finalize). Spliced after
# their `set` line by glidepath-catalog.gateOrchestratorLib; tests/gate_orchestrator_test.sh runs the rendered scripts, so what ships is
# what is tested. Needs bash, curl, jq, and kubectl for run-gates and finalize. Inputs by env:
#   PROMOTER_TOKEN_URL, PROMOTER_TOKEN_FILE   the broker's /promoter-token and the projected token (audience glidepath-promoter)
#   API_URL, ORCH_TOKEN_FILE                   glidepath-api and the projected token (audience glidepath-gate-orchestrator)
#   GITHUB_API                                 default https://api.github.com
#   PAC_APP_NAME                               "<applicationName>": a gate's check run is "<PAC_APP_NAME> / <gate>-"
#   NAMESPACE                                  the run's -cicd namespace
# Nothing here prints a token: a failed call prints the status and the response body, which carries none.

GITHUB_API="${GITHUB_API:-https://api.github.com}"
token=""
OWNER=""; REPO=""; APP=""

orch_log() { echo "gate-orchestrator: $*" >&2; }

# parse_repo <repo-url>: sets OWNER, REPO and APP; only a github.com gitops-<app> repository of this namespace's app.
parse_repo() {
  local m app
  [[ "$1" =~ ^https://github\.com/([A-Za-z0-9][A-Za-z0-9-]{0,38})/(gitops-[a-z0-9-]+)$ ]] || { orch_log "repo-url ${1:0:120} is not a github.com gitops-<app> repository"; return 1; }
  OWNER="${BASH_REMATCH[1]}"; REPO="${BASH_REMATCH[2]}"
  if [[ "${NAMESPACE:-}" =~ ^(app|infra)-([a-z0-9-]+)-cicd$ ]]; then
    app="${BASH_REMATCH[2]}"; APP="${app}"; m="gitops-${app}"; [[ "${BASH_REMATCH[1]}" == infra ]] && m="gitops-infra-${app}"
    [[ "${REPO}" == "${m}" ]] || { orch_log "${REPO} is not this namespace's gitops repository (${m})"; return 1; }
  else
    orch_log "namespace ${NAMESPACE:-?} is not an app's -cicd namespace"; return 1
  fi
}

# gate_checks_token: sets $token to the broker's gate-checks token (checks: write, pull_requests: read, on this app's gitops repo).
gate_checks_token() {
  local raw code
  raw="$(curl --silent --show-error --max-time 20 --retry 3 --retry-connrefused -w '\n%{http_code}' -X POST "${PROMOTER_TOKEN_URL}" \
    -H "Authorization: Bearer $(cat "${PROMOTER_TOKEN_FILE:-/var/run/secrets/promoter/token}")" -H "Content-Type: application/json" \
    -d '{"purpose":"gate-checks"}')" || { orch_log "the broker could not be reached"; return 1; }
  code="${raw##*$'\n'}"
  [[ "${code}" == 200 ]] || { orch_log "the broker refused a gate-checks token: HTTP ${code}: ${raw%$'\n'*}"; return 1; }
  token="$(jq -er .token <<<"${raw%$'\n'*}")" || { orch_log "the broker's answer has no token"; return 1; }
}

gh_() {
  curl --fail-with-body --silent --show-error --max-time 20 --retry 3 --retry-connrefused \
    -H "Authorization: Bearer ${token}" -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" "$@"
}

check_name() { printf '%s / %s-' "${PAC_APP_NAME}" "$1"; }

# check_post <gate> <status> <conclusion|""> <title> <summary> <head sha> [external id]: prints "<new check run id> <App id>" (callers run it in $(...), so nothing is set here).
check_post() {
  local out body
  body="$(jq -nc --arg n "$(check_name "$1")" --arg sha "$6" --arg ext "${7:-}" --arg st "$2" --arg c "$3" --arg t "$4" --arg s "$5" \
    '{name: $n, head_sha: $sha, status: $st, output: {title: $t, summary: $s}}
     + (if $ext == "" then {} else {external_id: $ext} end) + (if $c == "" then {} else {conclusion: $c} end)')"
  out="$(gh_ -X POST "${GITHUB_API}/repos/${OWNER}/${REPO}/check-runs" -d "${body}")" || { orch_log "could not post the ${1} check run: ${out:0:300}"; return 1; }
  jq -er '"\(.id) \(.app.id // "")"' <<<"${out}"
}

# check_patch <id> <status> <conclusion|""> <title> <summary>
check_patch() {
  local body
  body="$(jq -nc --arg st "$2" --arg c "$3" --arg t "$4" --arg s "$5" \
    '{status: $st, output: {title: $t, summary: $s}} + (if $c == "" then {} else {conclusion: $c} end)')"
  gh_ -X PATCH "${GITHUB_API}/repos/${OWNER}/${REPO}/check-runs/$1" -d "${body}" >/dev/null || { orch_log "could not patch check run $1"; return 1; }
}

# pr_head <number>: the pull request's current head commit
pr_head() { gh_ "${GITHUB_API}/repos/${OWNER}/${REPO}/pulls/$1" | jq -er '.head.sha'; }

# api_post <path> <json>: POST to glidepath-api with the orchestrator token; prints the body, returns 0 only on HTTP 200. 502/503/504 and
# no answer are retried. With API_DEADLINE set (a value of $SECONDS) no try starts, or waits, past it, and neither does the pause between tries.
api_post() {
  local raw code=000 i max pause
  for i in 1 2 3 4 5; do
    max=60
    if [[ -n "${API_DEADLINE:-}" ]]; then
      (( SECONDS < API_DEADLINE )) || break
      (( API_DEADLINE - SECONDS >= max )) || max=$(( API_DEADLINE - SECONDS ))
    fi
    raw="$(curl --silent --show-error --max-time "${max}" -w '\n%{http_code}' -X POST "${API_URL}$1" \
      -H "Authorization: Bearer $(cat "${ORCH_TOKEN_FILE:-/var/run/secrets/orchestrator/token}")" -H "Content-Type: application/json" -d "$2")" || raw=$'\n000'
    code="${raw##*$'\n'}"
    case "${code}" in
      200) printf '%s' "${raw%$'\n'*}"; return 0 ;;
      000|502|503|504)
        pause="${API_RETRY_SECONDS:-2}"
        if [[ -n "${API_DEADLINE:-}" ]]; then
          (( SECONDS < API_DEADLINE )) || break
          (( API_DEADLINE - SECONDS >= pause )) || pause=$(( API_DEADLINE - SECONDS ))
        fi
        sleep "${pause}" ;;
      *) printf '%s' "${raw%$'\n'*}" >&2; orch_log "glidepath-api answered HTTP ${code} to POST $1"; return 1 ;;
    esac
  done
  orch_log "glidepath-api did not answer POST $1 (HTTP ${code})"; return 1
}

# A child's Succeeded condition as "<status> <reason>"; "- -" before it has one.
child_state() { jq -r '[.status.conditions[]? | select(.type == "Succeeded")][0] | if . == null then "- -" else "\(.status) \(.reason // "-")" end' <<<"$1"; }
