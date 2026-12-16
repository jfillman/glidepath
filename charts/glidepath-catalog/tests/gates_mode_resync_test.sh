#!/usr/bin/env bash
# gates.mode and the onboarding resync (GO-4): the gitops half of deliver-onboarding-files, run end to end against a local origin, with the
# template ConfigMap the app chart really renders for each mode.
#
#   fanout -> orchestrated : exactly one PR change set: pull-request-gates.yaml ADDED, the eleven per-gate files DELETED, nothing else touched
#   orchestrated -> fanout : the reverse: pull-request-gates.yaml deleted, the eleven added
#   files the resync does not own are never deleted: pull-request-merged.yaml (it is delivered in both modes), a tenant's own
#     .tekton/pull-request-*.yaml with no BOILERPLATE/STUB marker, and any file not named pull-request-*.yaml
#   a repeat in the same mode delivers nothing (no PR)
#
# Usage: charts/glidepath-catalog/tests/gates_mode_resync_test.sh      (needs helm, yq, git, python3 with pyyaml)
set -u
cd "$(dirname "$0")/../../.."
fail=0
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
REAL_GIT="$(command -v git)"
cicd="$d/cicd.yaml"
printf 'apiVersion: platform/v1\nkind: PipelineConfig\nbuild: {agent: nodejs-20}\ndeploy: {environments: [{name: dev, tier: ground}]}\n' > "$cicd"
CPV=charts/glidepath-app/tests/fixtures/control-plane-values.yaml

# The templates each mode delivers: the gitops ConfigMap the app chart renders, one directory per mode.
for mode in fanout orchestrated; do
  mkdir -p "$d/tpl-$mode"
  helm template x charts/glidepath-app --namespace app-x-cicd -f "$cicd" -f "$CPV" --set gates.mode="$mode" \
    --set pipelinesAsCode.gitopsRepoProvenance=default_branch --show-only templates/configmaps/onboarding-templates.yaml > "$d/cm-$mode.yaml" \
    || { echo "FAIL render of gates.mode=$mode"; exit 1; }
  python3 - "$d/cm-$mode.yaml" "$d/tpl-$mode" <<'PY' || exit 1
import os, sys, yaml
for doc in yaml.safe_load_all(open(sys.argv[1])):
    if doc and doc["metadata"]["name"] == "onboarding-templates-gitops-repo":
        for k, v in doc["data"].items():
            open(os.path.join(sys.argv[2], k), "w").write(v)
        sys.exit(0)
sys.exit("no gitops ConfigMap")
PY
done
n_fan=$(ls "$d"/tpl-fanout/pull-request-*.yaml | wc -l | tr -d ' ')
[[ "$n_fan" == 12 ]] || { echo "FAIL fanout ConfigMap holds $n_fan pull-request files, expected 12 (eleven gates + merged)"; fail=1; }
[[ ! -e "$d/tpl-fanout/delivered.txt" && ! -e "$d/tpl-fanout/pull-request-gates.yaml" ]] || { echo "FAIL fanout ConfigMap carries orchestrated files"; fail=1; }
[[ "$(cat "$d/tpl-orchestrated/delivered.txt")" == $'pull-request-gates.yaml\npull-request-merged.yaml' ]] || { echo "FAIL delivered.txt is not gates + merged"; fail=1; }

helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml \
  --show-only templates/tasks/deliver-onboarding-files.yaml > "$d/task.yaml" || { echo "FAIL render of the Task"; exit 1; }
yq '.spec.steps[] | select(.name == "deliver-gitops-repo-files") | .script' "$d/task.yaml" > "$d/step.sh"
[[ -s "$d/step.sh" ]] || { echo "FAIL the step is not in the rendered Task"; exit 1; }
mkdir -p "$d/lib" "$d/bin"
cp catalog/lib/retry.sh "$d/lib/retry.sh"
printf 'github_app_installation_token() { echo test-token; }\n' > "$d/lib/github-app.sh"

# git: clone from the local origin; push is not made, but what the branch changed is recorded (name-status against the origin's main).
cat > "$d/bin/git" <<EOT
#!/usr/bin/env bash
case "\$1" in
  clone) exec "${REAL_GIT}" clone --quiet "file://\${ORIGIN}" "\${@: -1}" ;;
  push) echo "push" >> "\${CALLS}"; "${REAL_GIT}" diff --name-status HEAD~1 HEAD > "\${DIFF}"; rm -rf "\${TREE}"; cp -R .tekton "\${TREE}"; exit 0 ;;
  *) exec "${REAL_GIT}" "\$@" ;;
esac
EOT
printf '#!/usr/bin/env bash\necho "curl $*" >> "${CALLS}"\necho "[]"\n' > "$d/bin/curl"
chmod +x "$d/bin/git" "$d/bin/curl"

# An origin whose .tekton is what mode $1 delivered, plus files the resync does not own.
make_origin() {
  local mode="$1" o="$d/origin-$mode-$2" f b
  rm -rf "$o"; mkdir -p "$o/.tekton"
  local files
  if [[ -f "$d/tpl-$mode/delivered.txt" ]]; then files="$(sed "s#^#$d/tpl-$mode/#" "$d/tpl-$mode/delivered.txt")"; else files="$(ls "$d/tpl-$mode"/pull-request-*.yaml)"; fi
  for f in $files; do
    b="$(basename "$f")"
    sed -e 's|<APP_NAMESPACE>|app-shop-cicd|g' -e 's|<APP_NAME>|shop|g' "$f" > "$o/.tekton/$b"
  done
  printf 'name: a tenant file, no marker\n' > "$o/.tekton/pull-request-custom.yaml"
  printf '# a team note\nname: not boilerplate\n' > "$o/.tekton/pull-request-team.yaml"
  printf '# BOILERPLATE but not a pull-request file\nname: push-file\n' > "$o/.tekton/push-thing.yaml"
  printf 'name: README\n' > "$o/README.md"
  commit_origin "$o"
  echo "$o"
}
commit_origin() {
  "${REAL_GIT}" -C "$1" init -q -b main
  "${REAL_GIT}" -C "$1" add -A
  "${REAL_GIT}" -C "$1" -c user.name=t -c user.email=t@t.invalid commit -q -m base
}

run_step() { # <origin> <tpl-mode>; sets out, rc, and the recorded change in $d/calls
  : > "$d/calls"; : > "$d/diff"; rm -rf "$d/tree"
  sed "s#/opt/platform/onboarding-templates/gitops-repo#${d}/tpl-$2#g" "$d/step.sh" > "$d/step-local.sh"
  out="$(env -i PATH="$d/bin:$PATH" HOME="$d" TMPDIR="$d" PLATFORM_LIB="$d/lib" CALLS="$d/calls" DIFF="$d/diff" TREE="$d/tree" ORIGIN="$1" \
    GITOPS_REPO_URL=https://github.com/o/gitops-shop CLEARANCE_CHECKS=false APP_NAMESPACE=app-shop-cicd APP_NAME=shop \
    bash "$d/step-local.sh" 2>&1)"
  rc=$?
}

gates="pull-request-gates.yaml"
per_gate="agent-gates api-compat clearance-gate image-scan itsm policy-validation provenance qa sast sbom values"

check_switch() { # <from> <to> <expected added> <expected deleted>
  local from="$1" to="$2" added="$3" deleted="$4" o a_names d_names
  o="$(make_origin "$from" "to-$to")"
  run_step "$o" "$to"
  if (( rc != 0 )) || ! grep -q '^push' "$d/calls"; then
    echo "FAIL ${from} -> ${to}: rc=${rc}, no PR. Output: $(tail -4 <<<"$out")"; fail=1; return
  fi
  a_names="$(awk '$1=="A"{print $2}' "$d/diff" | sort | tr '\n' ' ')"
  d_names="$(awk '$1=="D"{print $2}' "$d/diff" | sort | tr '\n' ' ')"
  others="$(awk '$1!="A" && $1!="D" && $1!="M"{print}' "$d/diff" | tr '\n' ' ')"
  # a delivered file may differ in content (the Task rewrites task names); a file nobody should touch must not be in the diff at all
  for keep in pull-request-custom.yaml pull-request-team.yaml push-thing.yaml README.md; do grep -q "$keep" "$d/diff" && others="$others $keep"; done
  exp_a="$(for x in $added; do echo ".tekton/$x"; done | sort | tr '\n' ' ')"
  exp_d="$(for x in $deleted; do echo ".tekton/$x"; done | sort | tr '\n' ' ')"
  [[ "$a_names" == "$exp_a" ]] || { echo "FAIL ${from} -> ${to}: added [${a_names}] expected [${exp_a}]"; fail=1; }
  [[ "$d_names" == "$exp_d" ]] || { echo "FAIL ${from} -> ${to}: deleted [${d_names}] expected [${exp_d}]"; fail=1; }
  [[ -z "${others// /}" ]] || { echo "FAIL ${from} -> ${to}: files modified or renamed too: ${others}"; fail=1; }
  if [[ "$(grep -c '^D' "$d/diff")" != "$(wc -w <<<"$deleted" | tr -d ' ')" ]]; then echo "FAIL ${from} -> ${to}: wrong delete count"; fail=1; fi
  # the files the resync does not own are still there
  for keep in pull-request-custom.yaml pull-request-team.yaml push-thing.yaml; do
    if grep -qE "^D.*${keep}" "$d/diff"; then echo "FAIL ${from} -> ${to}: deleted ${keep}, which the resync does not own"; fail=1; fi
  done
  if grep -qE '^D.*pull-request-merged.yaml' "$d/diff"; then echo "FAIL ${from} -> ${to}: deleted pull-request-merged.yaml"; fail=1; fi
}

per_gate_files=""; for g in $per_gate; do per_gate_files="$per_gate_files pull-request-$g.yaml"; done
check_switch fanout orchestrated "$gates" "$per_gate_files"
check_switch orchestrated fanout "$per_gate_files" "$gates"

# a repeat in the same mode: what the first run wrote is current, so nothing is delivered and no PR is made (both modes)
for mode in fanout orchestrated; do
  other=orchestrated; [[ "$mode" == orchestrated ]] && other=fanout
  o="$(make_origin "$other" "first-$mode")"
  run_step "$o" "$mode"
  [[ -d "$d/tree" ]] || { echo "FAIL ${mode} first run made no PR"; fail=1; continue; }
  o2="$d/origin-$mode-again"; mkdir -p "$o2"; cp -R "$d/tree" "$o2/.tekton"
  commit_origin "$o2"
  run_step "$o2" "$mode"
  if (( rc != 0 )) || [[ "$out" != *"nothing to deliver"* ]] || grep -q '^push' "$d/calls"; then
    echo "FAIL ${mode} repeat: expected nothing to deliver. rc=${rc} $(tail -3 <<<"$out")"; fail=1
  fi
done

# delivered.txt naming a file the ConfigMap does not hold fails the step: never a silent half set
cp -R "$d/tpl-orchestrated" "$d/tpl-broken"; rm "$d/tpl-broken/$gates"
o="$(make_origin fanout broken)"; run_step "$o" broken
if (( rc == 0 )) || grep -q '^push' "$d/calls"; then echo "FAIL a delivered.txt naming a missing file did not stop the step"; fail=1; fi

(( fail == 0 )) && echo "ok: gates.mode resync (fanout->orchestrated adds 1 deletes 11, and back; foreign files kept; broken list stops)"
exit "$fail"
