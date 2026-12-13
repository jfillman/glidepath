#!/usr/bin/env bash
# cicd-validate's validate step (docs/admin/contract.md): the step that reads what fetch left in /work and runs
# `glidepath validate`. Extracted from the rendered Task and run with the real validator (tools/glidepath-validate,
# needs pyyaml + jsonschema) against fixtures: an unchanged PR runs nothing; a valid cicd.yaml passes with "valid"; an
# unknown key fails with its rule; an agent's loosened gate fails GP-SCOPE-002 while a person's identical change
# passes; a new cicd.yaml in an agent's PR is compared with nothing; a PR that removes cicd.yaml fails. Also: the
# Pipeline renders and the step runs .Values.cicdValidatorImage.
# Usage: charts/glidepath-catalog/tests/cicd_validate_test.sh
set -u
cd "$(dirname "$0")/../../.."
fail=0
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
V="charts/glidepath-catalog/tests/values.example.yaml"

helm template t charts/glidepath-catalog -f "$V" --show-only templates/tasks/cicd-validate.yaml > "$d/task.yaml" || { echo "FAIL render task"; exit 1; }
helm template t charts/glidepath-catalog -f "$V" --show-only templates/pipelines/cicd-validate-check.yaml > "$d/pipeline.yaml" || { echo "FAIL render pipeline"; exit 1; }
image="$(yq '.spec.steps[] | select(.name == "validate") | .image' "$d/task.yaml")"
want="$(yq '.cicdValidatorImage' charts/glidepath-catalog/values.yaml)"
[[ "$image" == "$want" && -n "$want" ]] && echo "ok   validate runs cicdValidatorImage ($image)" || { echo "FAIL validate image: '$image' (values: '$want')"; fail=1; }
# The value CI writes is <repo>:sha-<short>@sha256:<digest>: it must render unchanged, as a valid tag-and-digest reference.
pinned="ghcr.io/example/glidepath-validate:sha-0123abc@sha256:$(printf 'a%.0s' {1..64})"
got="$(helm template t charts/glidepath-catalog -f "$V" --set "cicdValidatorImage=$pinned" --show-only templates/tasks/cicd-validate.yaml | yq '.spec.steps[] | select(.name == "validate") | .image')"
[[ "$got" == "$pinned" ]] && echo "ok   a tag@digest cicdValidatorImage renders unchanged" || { echo "FAIL tag@digest image: '$got'"; fail=1; }
[[ "$want" =~ ^[^@]+:sha-[0-9a-f]+(@sha256:[0-9a-f]{64})?$ ]] && echo "ok   cicdValidatorImage is sha-<short>[@sha256:<digest>]" || { echo "FAIL cicdValidatorImage form: '$want'"; fail=1; }
# The idempotency parse in validate-image-ci reads the commit out of either form.
for v in "x/y:sha-0123abc" "$pinned"; do
  c="$(printf 'cicdValidatorImage: %s\n' "$v" | sed -n 's|^cicdValidatorImage: .*:sha-||p' | sed 's|@.*||')"
  [[ "$c" == 0123abc ]] && echo "ok   commit parsed from $v" || { echo "FAIL commit parse of $v: '$c'"; fail=1; }
done
[[ "$(yq '.spec.finally[0].params[] | select(.name == "post-comment") | .value' "$d/pipeline.yaml")" == '$(tasks.cicd-validate.results.changed)' ]] \
  && echo "ok   the PR comment follows the changed result" || { echo "FAIL post-comment wiring"; fail=1; }

# The step, with /work and the result path pointed at this test's directory.
yq '.spec.steps[] | select(.name == "validate") | .script' "$d/task.yaml" \
  | sed -e "s|\"/work\"|\"$d/work\"|" -e "s|\$(results.findings-summary.path)|$d/summary|" > "$d/validate.py"
grep -q "glidepath-validate" "$d/validate.py" || { echo "FAIL validate step not found in the rendered Task"; exit 1; }
mkdir -p "$d/bin"; printf '#!/usr/bin/env bash\nexec "%s/tools/glidepath-validate" "$@"\n' "$PWD" > "$d/bin/glidepath-validate"; chmod +x "$d/bin/glidepath-validate"

# run <name> <expected rc> <meta json or ""> [head file] [base file] ; then expect <substring>...
run() {
  local name="$1" want_rc="$2" meta="$3" head="${4:-}" base="${5:-}"
  rm -rf "$d/work" "$d/summary"; mkdir -p "$d/work"
  [[ -n "$meta" ]] && printf '%s' "$meta" > "$d/work/meta.json"
  [[ -n "$head" ]] && cp "$head" "$d/work/head.yaml"
  [[ -n "$base" ]] && cp "$base" "$d/work/base.yaml"
  out="$(PATH="$d/bin:$PATH" python3 "$d/validate.py" 2>&1)"; rc=$?
  summary="$(cat "$d/summary" 2>/dev/null || true)"
  if [[ "$rc" == "$want_rc" ]]; then echo "ok   $name (exit $rc, summary: ${summary:-none})"; else echo "FAIL $name: exit $rc, wanted $want_rc"; echo "$out" | sed 's/^/    /'; fail=1; fi
}
expect() { # <name> <substring> (in the last run's output or summary)
  if [[ "$out$summary" == *"$1"* ]]; then echo "ok   says: $1"; else echo "FAIL expected '$1' in:"; echo "$out" | sed 's/^/    /'; echo "    summary: $summary"; fail=1; fi
}

ex=docs/user/examples/02-standard-ci.yaml
META='{"pr": "7", "head": "abcdef0123", "mergeBase": "0123456789", "author": "someone", "agent": AGENT, "base": BASE}'
person="${META//AGENT/false}"; person="${person//BASE/true}"
agent="${META//AGENT/true}"; agent="${agent//BASE/true}"
agent_new="${META//AGENT/true}"; agent_new="${agent_new//BASE/false}"

run "unchanged PR runs nothing" 0 ""
expect "unchanged"

run "a valid cicd.yaml passes" 0 "$person" "$ex"
expect "PASS: cicd-validate - valid"

yq '.build.cahce = {"enabled": true}' "$ex" > "$d/typo.yaml"
run "an unknown key fails with its rule" 1 "$person" "$d/typo.yaml"
expect "GP-SCHEMA-001"
expect "FAIL: cicd-validate - 1 error(s): GP-SCHEMA-001"

yq '.governance.sast = true' "$ex" > "$d/base.yaml"
yq '.governance.sast = false' "$ex" > "$d/loosened.yaml"
run "an agent loosening a gate fails GP-SCOPE-002" 1 "$agent" "$d/loosened.yaml" "$d/base.yaml"
expect "GP-SCOPE-002"
expect "agent rules against the merge base 0123456"
run "a person making the same change passes" 0 "$person" "$d/loosened.yaml" "$d/base.yaml"
expect "valid"

# The propose class: an agent adds a Flight environment. It passes, and says a person must merge it; a person's own PR does not.
yq '.deploy.environments += [{"name": "prod", "tier": "flight", "cluster": "hangar-prod"}]' "$ex" > "$d/flight.yaml"
yq '.deploy.environments |= map(select(.tier != "flight"))' "$ex" > "$d/noflight-base.yaml"
run "an agent adding a Flight environment passes and needs a person" 0 "$agent" "$d/flight.yaml" "$d/noflight-base.yaml"
expect "NEEDS A PERSON  /deploy/environments/prod"
expect "needs a person to merge: /deploy/environments/prod"
run "a person adding the same Flight environment has no such note" 0 "$person" "$d/flight.yaml" "$d/noflight-base.yaml"
[[ "$out$summary" != *"needs a person"* ]] && echo "ok   a person's change is not marked" || { echo "FAIL a person's change was marked needs-person"; fail=1; }

printf '{}\n' > "$d/empty.yaml"
run "an agent adding cicd.yaml is compared with nothing" 1 "$agent_new" "$ex" "$d/empty.yaml"
expect "no cicd.yaml there: every field counts as added"
expect "GP-SCOPE-001"

run "a PR that removes cicd.yaml fails" 1 "$person"
expect "leaves the repository without a cicd.yaml"

# The fetch step collects the changed paths a page at a time. A page's files JSON carries every patch, so it must reach
# jq through stdin, never an argument (an argument holds at most 128 KiB: "Argument list too long", backstage#264).
line="$(yq '.spec.steps[] | select(.name == "fetch") | .script' "$d/task.yaml" | grep -E '^\s*paths="\$\(printf' || true)"
if [[ -z "$line" ]]; then echo "FAIL the fetch step does not collect paths through stdin"; fail=1; else
  big="$(python3 -c 'import json; print(json.dumps([{"filename": "src/f%d.ts" % i, "patch": "x" * 4000} for i in range(100)] + [{"filename": "cicd.yaml", "previous_filename": "old.yaml", "patch": "y"}]))')"
  got="$(paths='["a"]'; batch="$big"; eval "$line"; echo "$paths")"
  [[ "$(jq length <<<"$got")" == 103 && "$(jq -r '.[-2:] | join(",")' <<<"$got")" == "cicd.yaml,old.yaml" ]] \
    && echo "ok   a 400 KB files page is read through stdin (103 paths)" || { echo "FAIL large files page: $(head -c 200 <<<"$got")"; fail=1; }
fi

[[ "${fail}" == 0 ]] && echo "PASS cicd_validate_test" || exit 1
