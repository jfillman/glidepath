#!/usr/bin/env bash
# hack/apply-guardrail-ruleset.sh modes and guard (gate orchestration GO-5), and hack/apply-agent-gates-ruleset.sh's
# gitops/orchestrated handling. No network: `gh` is the stand-in in tests/fixtures/ruleset/gh, which serves a repository's
# .tekton/ from a directory and logs every call. Covers: fan-out unchanged (against a frozen copy of the script as it was
# before GO-5), orchestrated binding to the platform App, each refusal (exit 3, with its reason), a dry run that makes no
# write call, and that this test would notice a broken guard (a mutated copy of the script accepts what the real one refuses).
# The shipped templates are the fixtures, so the real fan-out and orchestrated file sets must pass their own guard.
# Needs jq, yq. Usage: charts/glidepath-catalog/tests/apply_ruleset_guard_test.sh
set -u
cd "$(dirname "$0")/../../.." || exit 1
root="$(pwd)"
fail=0
tmp="$(mktemp -d)"
fx="${root}/charts/glidepath-catalog/tests/fixtures/ruleset"
tpl="${root}/charts/glidepath-app/files/onboarding-templates"
ok()  { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fail=1; }
expect() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1: got [$2] want [$3]"; fi; }
contains() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else bad "$1: output lacks [$3]: $2"; fi; }

mkdir -p "${tmp}/bin" && cp "${fx}/gh" "${tmp}/bin/gh"
export PATH="${tmp}/bin:${PATH}"
export STUB_LOG="${tmp}/calls.log"
unset STUB_FAIL STUB_NO_TEKTON STUB_TRUNCATE_TREE STUB_SHORT_FILE STUB_RULESET_ID STUB_BRANCH GLIDEPATH_PLATFORM_APP_ID

# edit_file FILE SED-EXPR: in place, without sed -i (its argument differs between macOS and Linux)
edit_file() { sed -e "$2" "$1" > "$1.new" && mv "$1.new" "$1"; }

# repository fixtures: a fan-out .tekton/ and an orchestrated one, straight from the shipped templates
mkdir -p "${tmp}/fan" "${tmp}/orch"
cp "${tpl}"/gitops-repo/pull-request-*.yaml "${tmp}/fan/"
cp "${tpl}/gitops-repo/pull-request-merged.yaml" "${tmp}/orch/"
cp "${tpl}/gitops-repo-orchestrated/pull-request-gates.yaml" "${tmp}/orch/"
nfan="$(find "${tmp}/fan" -type f | wc -l | tr -d ' ')"; norch="$(find "${tmp}/orch" -type f | wc -l | tr -d ' ')"
if [[ "${nfan}" -ge 11 && "${norch}" -eq 2 ]]; then ok "fixtures: fan-out ${nfan} files, orchestrated ${norch}"; else bad "fixtures: ${nfan}/${norch}"; fi

RS=hack/apply-guardrail-ruleset.sh
PLAT=1001   # made-up ids: the platform App and the Pipelines as Code App
PAC=1002
# run SCRIPT DIR args... -> stdout in $out, stderr in $err, exit in $rc; the call log is reset first
run() { local script="$1" dir="$2"; shift 2; : > "${STUB_LOG}"
  STUB_DIR="${dir}" "${script}" "$@" >"${tmp}/out" 2>"${tmp}/err"; rc=$?; out="$(cat "${tmp}/out")"; err="$(cat "${tmp}/err")"; }
ctx() { grep -v '^#' <<<"$1" | jq -r '.rules[]|select(.type=="required_status_checks")|.parameters.required_status_checks[]|"\(.context)=\(.integration_id)"' | tr '\n' ' '; }
writes() { grep -cE '(^| )(-X|--method|--input|-f|-F|--field)( |$)' "${STUB_LOG}" || true; }
calls() { wc -l < "${STUB_LOG}" | tr -d ' '; }

# ---- fan-out: exactly what it was (a frozen copy of the script before GO-5), whatever the arguments
mkdir -p "${tmp}/old/hack" && cp "${fx}/apply-guardrail-ruleset.fanout-baseline.sh" "${tmp}/old/hack/apply-guardrail-ruleset.sh"
ln -s "${root}/charts" "${tmp}/old/charts"
printf 'releaseGuardrailOverrides:\n  sbom: { required: false }\n  qa: { required: true }\npromotion:\n  enabled: true\n  pinDigest: true\nreleaseGuardrailOverridesByApp:\n  flight-api:\n    qa: { required: false }\n' > "${tmp}/v1.yaml"
printf 'agentGates:\n  clearanceUrl: http://clearance.invalid\n  clearanceChecks: true\n  clearanceAppId: "77"\n' > "${tmp}/v2.yaml"
n=0
while IFS= read -r argline; do
  # shellcheck disable=SC2086
  new="$(STUB_DIR="${tmp}/fan" "${RS}" --dry-run --integration-id ${PAC} ${argline} 2>/dev/null)"; newrc=$?
  # the old script has no --mode (it would read the flag and its value as two repositories)
  # shellcheck disable=SC2086
  old="$("${tmp}/old/hack/apply-guardrail-ruleset.sh" --dry-run --integration-id ${PAC} ${argline#--mode fanout } 2>/dev/null)"; oldrc=$?
  if [[ "${new}" == "${old}" && ${newrc} -eq ${oldrc} && -n "${new}" ]]; then n=$((n+1)); else bad "fan-out output differs from the pre-GO-5 script for: ${argline} (rc ${newrc}/${oldrc})"; fi
done <<EOT
x/y
--approvals 0 x/y
-f ${tmp}/v1.yaml x/gitops-flight-api
-f ${tmp}/v1.yaml x/gitops-other
-f ${tmp}/v1.yaml --bypass-app-id 5 --bypass-app-id 6 --integration-id 9 x/gitops-a x/gitops-b
-f ${tmp}/v2.yaml x/gitops-a
--mode fanout x/y
EOT
expect "fan-out dry-run output identical to the pre-GO-5 script on all argument sets" "${n}" 7
run "${RS}" "${tmp}/fan" --dry-run --integration-id ${PAC} x/gitops-a
expect "fan-out against a conforming repository: exit 0" "${rc}" 0
expect "fan-out: every gate bound to the PaC App's id" "$(ctx "${out}")" \
  "Glidepath / sast-=${PAC} Glidepath / image-scan-=${PAC} Glidepath / provenance-=${PAC} Glidepath / sbom-=${PAC} Glidepath / values-=${PAC} Glidepath / itsm-=${PAC} Glidepath / policy-validation-=${PAC} Glidepath / agent-gates-=${PAC} "

# ---- orchestrated: the same checks, bound to the platform App
run "${RS}" "${tmp}/orch" --dry-run --mode orchestrated --platform-app-id ${PLAT} x/gitops-a
expect "orchestrated against a conforming repository: exit 0" "${rc}" 0
expect "orchestrated: every Glidepath check bound to the platform App" "$(ctx "${out}")" \
  "Glidepath / sast-=${PLAT} Glidepath / image-scan-=${PLAT} Glidepath / provenance-=${PLAT} Glidepath / sbom-=${PLAT} Glidepath / values-=${PLAT} Glidepath / itsm-=${PLAT} Glidepath / policy-validation-=${PLAT} Glidepath / agent-gates-=${PLAT} "
run "${RS}" "${tmp}/orch" --dry-run --mode orchestrated --platform-app-id ${PLAT} -f "${tmp}/v1.yaml" x/gitops-flight-api
expect "orchestrated with promotion on: image-promotion is bound too; per-app advisory gates are still left out" "$(ctx "${out}")" \
  "Glidepath / sast-=${PLAT} Glidepath / image-scan-=${PLAT} Glidepath / provenance-=${PLAT} Glidepath / values-=${PLAT} Glidepath / itsm-=${PLAT} Glidepath / policy-validation-=${PLAT} Glidepath / agent-gates-=${PLAT} Glidepath / image-promotion-=${PLAT} "
run "${RS}" "${tmp}/orch" --dry-run --mode orchestrated --platform-app-id ${PLAT} -f "${tmp}/v2.yaml" x/gitops-a
contains "orchestrated: the Clearance App's checks keep the Clearance id" "$(ctx "${out}")" "Clearance / agent-identity=77 Clearance / agent-scope=77"
contains "orchestrated: the platform id is on the Glidepath checks beside them" "$(ctx "${out}")" "Glidepath / sast-=${PLAT}"
GLIDEPATH_PLATFORM_APP_ID=${PLAT} run "${RS}" "${tmp}/orch" --dry-run --mode orchestrated x/gitops-a
expect "orchestrated: the id may come from GLIDEPATH_PLATFORM_APP_ID" "${rc}" 0
run "${RS}" "${tmp}/orch" --dry-run --mode orchestrated x/gitops-a
expect "orchestrated without an id: exit 2" "${rc}" 2; contains "orchestrated without an id: says what to give" "${err}" "--platform-app-id"
expect "orchestrated without an id: no call at all" "$(calls)" 0
run "${RS}" "${tmp}/orch" --dry-run --mode orchestrated --platform-app-id abc x/gitops-a
expect "orchestrated with a non-numeric id: exit 2" "${rc}" 2
run "${RS}" "${tmp}/orch" --dry-run --mode sideways --platform-app-id ${PLAT} x/gitops-a
expect "an unknown mode: exit 2" "${rc}" 2

# ---- refusals: exit 3, the reason said, no ruleset printed, nothing written
name=""
refused() { # TEXT: the reason the last run must have given
  expect "refused: ${name} (exit 3)" "${rc}" 3
  contains "refused: ${name} (says why)" "${err}" "$1"
  expect "refused: ${name} (prints no ruleset)" "${out}" ""
  expect "refused: ${name} (no write call)" "$(writes)" 0
}
orch_args=(--dry-run --mode orchestrated --platform-app-id "${PLAT}")
name="orchestrated ruleset on a fan-out file set"; run "${RS}" "${tmp}/fan" "${orch_args[@]}" x/gitops-a; refused "still has the fan-out per-gate files"
contains "refused: ${name} (and that there is no gates file)" "${err}" "no .tekton/pull-request-gates.yaml"
name="fan-out ruleset on an orchestrated file set"; run "${RS}" "${tmp}/orch" --dry-run x/gitops-a; refused "carries .tekton/pull-request-gates.yaml"
contains "refused: ${name} (and the missing gate files)" "${err}" "no .tekton/pull-request-sast.yaml"

for d in fanold orchold fanname orchname fanmiss orchmiss fanempty fan2; do mkdir -p "${tmp}/${d}"; done
cp "${tmp}"/fan/* "${tmp}/fanold/"; cp "${tmp}"/fan/* "${tmp}/fanname/"; cp "${tmp}"/fan/* "${tmp}/fanmiss/"; cp "${tmp}"/fan/* "${tmp}/fanempty/"; cp "${tmp}"/fan/* "${tmp}/fan2/"
cp "${tmp}"/orch/* "${tmp}/orchold/"; cp "${tmp}"/orch/* "${tmp}/orchname/"; cp "${tmp}/orch/pull-request-merged.yaml" "${tmp}/orchmiss/"
# only the trigger is old: the file keeps its own generateName, so the trigger is the one reason to refuse it (the mutation below relies on that)
for f in orchold/pull-request-gates.yaml fanold/pull-request-sast.yaml; do
  edit_file "${tmp}/${f}" "s#target_branch == \"main\"'#target_branch == \"main\" \&\& head.ref.startsWith(\"release-\")'#"
done
if grep -q 'startsWith("release-")' "${tmp}/orchold/pull-request-gates.yaml" && grep -q 'startsWith("release-")' "${tmp}/fanold/pull-request-sast.yaml"; then ok "fixture: the old trigger is written"; else bad "fixture: the old trigger was not written"; fi
name="a trigger older than CG-8 (orchestrated)"; run "${RS}" "${tmp}/orchold" "${orch_args[@]}" x/gitops-a; refused "not the current one"
contains "refused: ${name} (names the file)" "${err}" ".tekton/pull-request-gates.yaml has the trigger"
name="a trigger older than CG-8 (fan-out)"; run "${RS}" "${tmp}/fanold" --dry-run x/gitops-a; refused "not the current one"
contains "refused: ${name} (names the file)" "${err}" ".tekton/pull-request-sast.yaml has the trigger"
edit_file "${tmp}/orchname/pull-request-gates.yaml" 's#generateName: gates-#generateName: other-#'
name="a gates file whose generateName would name another check"; run "${RS}" "${tmp}/orchname" "${orch_args[@]}" x/gitops-a; refused "has generateName 'other-'"
edit_file "${tmp}/fanname/pull-request-sbom.yaml" 's#generateName: sbom-#generateName: sboms-#'
name="a gate file whose generateName would name another check"; run "${RS}" "${tmp}/fanname" --dry-run x/gitops-a; refused "has generateName 'sboms-'"
rm -f "${tmp}/fanmiss/pull-request-sbom.yaml"
name="a required gate file missing (fan-out)"; run "${RS}" "${tmp}/fanmiss" --dry-run x/gitops-a; refused "no .tekton/pull-request-sbom.yaml"
name="the gates file missing (orchestrated)"; run "${RS}" "${tmp}/orchmiss" "${orch_args[@]}" x/gitops-a; refused "no .tekton/pull-request-gates.yaml"
: > "${tmp}/fanempty/pull-request-values.yaml"
name="a gate file that is empty (fan-out)"; run "${RS}" "${tmp}/fanempty" --dry-run x/gitops-a; refused "0 bytes"
# an advisory gate's file is not required: qa is advisory by default
rm -f "${tmp}/fan2/pull-request-qa.yaml"
run "${RS}" "${tmp}/fan2" --dry-run x/gitops-a; expect "fan-out: an advisory gate's missing file is not a refusal" "${rc}" 0
# a gate the cluster's values drop from the ruleset is not required either
printf 'releaseGuardrailOverrides:\n  sbom: { required: false }\n' > "${tmp}/nosbom.yaml"
run "${RS}" "${tmp}/fanmiss" --dry-run -f "${tmp}/nosbom.yaml" x/gitops-a; expect "fan-out: a gate the values make advisory needs no file" "${rc}" 0

# the gates start on pull requests to main only, so another default branch could never report a required check
name="a default branch the gates do not cover (fan-out)"; STUB_BRANCH=develop run "${RS}" "${tmp}/fan" --dry-run x/gitops-a; refused "the default branch is develop"
name="a default branch the gates do not cover (orchestrated)"; STUB_BRANCH=develop run "${RS}" "${tmp}/orch" "${orch_args[@]}" x/gitops-a; refused "the default branch is develop"

# reads that fail or come back short: fail closed
for f in repo tree file; do
  name="a failed read (${f})"; STUB_FAIL=${f} run "${RS}" "${tmp}/fan" --dry-run x/gitops-a; refused "cannot read"
done
name="no .tekton directory"; STUB_NO_TEKTON=1 run "${RS}" "${tmp}/fan" --dry-run x/gitops-a; refused "cannot read .tekton/"
name="a truncated listing"; STUB_TRUNCATE_TREE=1 run "${RS}" "${tmp}/fan" --dry-run x/gitops-a; refused "truncated"
name="a short file body"; STUB_SHORT_FILE=pull-request-sast.yaml run "${RS}" "${tmp}/fan" --dry-run x/gitops-a; refused "a short or unverifiable read"
name="a failed read (orchestrated)"; STUB_FAIL=file run "${RS}" "${tmp}/orch" "${orch_args[@]}" x/gitops-a; refused "cannot read"
name="a truncated listing (orchestrated)"; STUB_TRUNCATE_TREE=1 run "${RS}" "${tmp}/orch" "${orch_args[@]}" x/gitops-a; refused "truncated"

# ---- the dry run reads and writes nothing
run "${RS}" "${tmp}/orch" "${orch_args[@]}" x/gitops-a
if [[ "$(calls)" -gt 0 ]]; then ok "dry run: the guard read the repository ($(calls) calls)"; else bad "dry run: no read calls were made"; fi
expect "dry run: no write call (no -X, --input or field)" "$(writes)" 0
expect "dry run: every call is a plain GET of repos/" "$(grep -vcE '^api (-H Accept: [^ ]+ )?repos/[^ ]+$' "${STUB_LOG}" || true)" 0

# ---- applying
run "${RS}" "${tmp}/orch" --mode orchestrated --platform-app-id ${PLAT} x/gitops-a
expect "apply (orchestrated, guard passes): exit 0 and a POST" "${rc}:$(grep -c 'api -X POST repos/x/gitops-a/rulesets' "${STUB_LOG}")" "0:1"
STUB_RULESET_ID=42 run "${RS}" "${tmp}/orch" --mode orchestrated --platform-app-id ${PLAT} x/gitops-a
expect "apply (orchestrated) on an existing ruleset: a PUT" "$(grep -c 'api -X PUT repos/x/gitops-a/rulesets/42' "${STUB_LOG}")" 1
run "${RS}" "${tmp}/fan" x/gitops-a
expect "apply (fan-out, guard passes): exit 0 and a POST" "${rc}:$(grep -c 'api -X POST repos/x/gitops-a/rulesets' "${STUB_LOG}")" "0:1"
run "${RS}" "${tmp}/fan" --mode orchestrated --platform-app-id ${PLAT} x/gitops-a
expect "apply (orchestrated on fan-out files): refused, no write call" "${rc}:$(writes)" "3:0"
# two repositories, the second unreadable: nothing is applied to the first either
mkdir -p "${tmp}/bin2"; cat > "${tmp}/bin2/gh" <<EOS
#!/usr/bin/env bash
case "\$*" in *x/gitops-bad*) STUB_FAIL=tree exec "${tmp}/bin/gh" "\$@";; *) exec "${tmp}/bin/gh" "\$@";; esac
EOS
chmod +x "${tmp}/bin2/gh"
: > "${STUB_LOG}"; PATH="${tmp}/bin2:${PATH}" STUB_DIR="${tmp}/fan" "${RS}" x/gitops-good x/gitops-bad >"${tmp}/out" 2>"${tmp}/err"; rc=$?
expect "two repositories, the second refused: exit 3 and nothing applied to the first" "${rc}:$(writes)" "3:0"
contains "two repositories: the refusal names the repository" "$(cat "${tmp}/err")" "x/gitops-bad: refused"

# ---- this test notices a broken guard: with the trigger comparison removed, the old-trigger repository is accepted
mkdir -p "${tmp}/mut/hack" && ln -s "${root}/charts" "${tmp}/mut/charts"
sed -e 's#\[\[ "${trig}" == "${current_trigger}" \]\] || why+=#true || why+=#' "${RS}" > "${tmp}/mut/hack/apply-guardrail-ruleset.sh"
chmod +x "${tmp}/mut/hack/apply-guardrail-ruleset.sh"
if cmp -s "${RS}" "${tmp}/mut/hack/apply-guardrail-ruleset.sh"; then bad "mutation: the sed changed nothing"; fi
STUB_DIR="${tmp}/fanold" "${tmp}/mut/hack/apply-guardrail-ruleset.sh" --dry-run x/gitops-a >/dev/null 2>&1; mrc=$?
expect "mutation: the broken guard accepts the old trigger (so the refusal tests above would fail on it)" "${mrc}" 0

# ---- apply-agent-gates-ruleset.sh: app repos only, in both gate modes
AG=hack/apply-agent-gates-ruleset.sh
run "${AG}" "${tmp}/orch" --dry-run x/gitops-a
expect "agent-gates script: a gitops repo is refused" "${rc}" 2; contains "agent-gates script: points at the guardrail script, both modes" "${err}" "fan-out and in orchestrated mode alike"
mkdir -p "${tmp}/app"; printf 'x: 1\n' > "${tmp}/app/pull-request-agent-gates.yaml"; cp "${tmp}/app/pull-request-agent-gates.yaml" "${tmp}/app/pull-request-cicd-validate.yaml"
run "${AG}" "${tmp}/app" x/app
expect "agent-gates script: an app repo with its files is applied (a POST)" "${rc}:$(grep -c 'api -X POST repos/x/app/rulesets' "${STUB_LOG}")" "0:1"
run "${AG}" "${tmp}/orch" x/app
expect "agent-gates script: an orchestrated file set under an app name is refused" "${rc}" 1
contains "agent-gates script: and says it is the orchestrated gitops file set" "${err}" "orchestrated gitops file set"
expect "agent-gates script: nothing written" "$(writes)" 0
run "${AG}" "${tmp}/orchmiss" x/app
expect "agent-gates script: no file at all keeps the old advice" "${rc}" 1; contains "agent-gates script: old advice" "${err}" "run its onboarding resync first"

rm -rf "${tmp}"
if [[ ${fail} -eq 0 ]]; then echo "OK: the ruleset script's modes and guard"; fi
exit ${fail}
