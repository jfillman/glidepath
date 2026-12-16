# files/lib/release-base.sh - the base side of the clearance gate's render (W-25 PR 3): the chart and the injected values it was
# last released with, read from this app's own release record. It rides in the fetch step's environment (RELEASE_BASE_LIB), not in its
# script (see the RELEASE_SOURCE_LIB comment in tasks/clearance-gate.yaml).
#
# The record is `release-tracking-<chain id>`; join-release wrote `renderInputs` to it (PR 2) from the head side of the gate run
# that cleared the release. The base of a later gate is the record with the newest `healthyAt` for the same app, cluster and
# environment, whatever its state is now: the running release is `superseded` from a newer one's first fact on, also when that newer
# one then fails. A record that never was healthy is not a base (a clearance registered for it does not mean it deployed).
# Anything wrong with it is not a failure: the base is then the one Git gives (B2), and REL_WHY says why for the check summary.
#
# Nothing from the record reaches a command or a file except through jq and python's json: the shape is checked here first
# (what join-release checked when it wrote, again, because a record is data), and the chart coordinates go through valid_chart_source
# before anything is fetched. The commit, not the tag or branch, is what is fetched.
#
#   release_base <cluster> <env>   sets REL_RECORD (name), REL_BASE (the checked inputs) and REL_RES (the chart to fetch, as
#                                  {repoURL, path, targetRevision: <commit>}); returns 1 with REL_WHY set when there is none
#   release_base_dir               sets CHART_DIR for REL_RES, fetching the commit once per run; returns 1 with REL_WHY set when the
#                                  coordinates are refused or the commit cannot be fetched
# Needs from the step: kubectl, jq, NAMESPACE, APP_NAME, and (release_base_dir) valid_chart_source, repo_auth, with_retry,
# fetched_commit, git_auth_clear and /work/chart-resolved/index.tsv.
release_base() { # <cluster> <env>
  local cluster="$1" renv="$2" records rec
  REL_RECORD=""; REL_BASE=""; REL_RES=""; REL_WHY=""
  records="$(kubectl get configmap -n "${NAMESPACE}" -l "hangar.io/subcomponent=release-tracking,hangar.io/app=${APP_NAME},hangar.io/env=${renv},hangar.io/cluster=${cluster}" -o json 2>/dev/null)" \
    || { REL_WHY="the release records could not be read"; return 1; }
  rec="$(jq -c '[.items[] | select((.data.healthyAt // "") != "")] | sort_by(.data.healthyAt) | last // empty' <<<"${records}" 2>/dev/null)" \
    || { REL_WHY="the release records could not be read"; return 1; }
  [[ -n "${rec}" ]] || { REL_WHY="no healthy release record for this environment"; return 1; }
  REL_RECORD="$(jq -r '.metadata.name // ""' <<<"${rec}")"
  [[ "${REL_RECORD}" =~ ^release-tracking-[a-z0-9-]{1,200}$ ]] || { REL_RECORD=""; REL_WHY="the newest healthy release record has a name that is not one"; return 1; }
  [[ "$(jq -r '.data.renderInputs // ""' <<<"${rec}")" != "" ]] \
    || { REL_WHY="the newest healthy release record (${REL_RECORD}) has no render inputs (written before they were kept, or too large to join)"; return 1; }
  REL_BASE="$(jq -c '
    def s($re): type == "string" and test($re);
    (.data.renderInputs | if length > 1500 then error("size") else fromjson end)
    | select(type == "object" and (keys - ["chart", "observability", "serviceNamespacePattern"] == [])
        and (.chart | type == "object" and (keys - ["repoURL", "path", "chart", "targetRevision", "resolvedCommit"] == [])
             and (.repoURL | s("^https://[a-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\\z"))
             and (.resolvedCommit | s("^[0-9a-f]{40}\\z"))
             and (.targetRevision | s("^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}\\z") and (contains("..") | not))
             and ((.chart // "") == "")
             and ((.path // "") | s("^[A-Za-z0-9._/-]{0,200}\\z") and (contains("..") | not) and (startswith("/") | not)))
        and ((.observability // {}) | type == "object" and (keys - ["namespace", "instrumentation", "runtime"] == []) and ([.[]] | all(s("^[A-Za-z0-9._/:-]{0,253}\\z"))))
        and ((.serviceNamespacePattern // "x") | s("^[A-Za-z0-9{}._-]{1,100}\\z")))' <<<"${rec}" 2>/dev/null)" || REL_BASE=""
  if [[ -z "${REL_BASE}" ]]; then REL_WHY="the render inputs of ${REL_RECORD} are not of the expected shape, or name no commit of a git chart"; return 1; fi
  REL_RES="$(jq -c '.chart | {repoURL, path: (.path // ""), targetRevision: .resolvedCommit}' <<<"${REL_BASE}")"
}
release_base_dir() {
  local repo sha path key dir n
  repo="$(jq -r .repoURL <<<"${REL_RES}")"; sha="$(jq -r .targetRevision <<<"${REL_RES}")"; path="$(jq -r .path <<<"${REL_RES}")"
  valid_chart_source "${repo}" "${sha}" "${path:-.}" "" \
    || { REL_WHY="the chart coordinates in ${REL_RECORD} are not an allowed chart source (https git host from chartSources, plain path)"; return 1; }
  key="$(jq -c '[(.repoURL | sub("/$"; "") | sub("\\.git$"; "")), .path, "", .targetRevision]' <<<"${REL_RES}")"
  dir="$(K="${key}" awk -F'\t' '$1 == ENVIRON["K"] {print $2; exit}' /work/chart-resolved/index.tsv)"
  if [[ -z "${dir}" ]]; then
    n=$(( $(awk 'END {print NR}' /work/chart-resolved/index.tsv) + 1 ))
    mkdir -p "/work/charts/${n}"
    if ! { repo_auth "${repo}" && git -C "/work/charts/${n}" init --quiet && with_retry 3 -- git -C "/work/charts/${n}" fetch --quiet --depth 1 "${CLONE_URL}" "${sha}" \
           && git -C "/work/charts/${n}" checkout --quiet FETCH_HEAD; }; then
      rm -f "/work/charts/${n}/.git/config"; git_auth_clear
      REL_WHY="the commit recorded in ${REL_RECORD} could not be fetched from its chart repository"; return 1
    fi
    rm -f "/work/charts/${n}/.git/config"; git_auth_clear
    [[ "$(fetched_commit "/work/charts/${n}")" == "${sha}" ]] || { REL_WHY="the checkout of the commit recorded in ${REL_RECORD} is at another commit"; return 1; }
    dir="/work/charts/${n}/${path:-.}"
    [[ -f "${dir}/Chart.yaml" ]] || { REL_WHY="the commit recorded in ${REL_RECORD} has no chart at its recorded path"; return 1; }
    printf '%s\t%s\t%s\n' "${key}" "${dir}" "${sha}" >> /work/chart-resolved/index.tsv
  fi
  CHART_DIR="${dir}"
}
