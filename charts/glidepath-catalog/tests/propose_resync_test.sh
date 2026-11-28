#!/usr/bin/env bash
# propose-resync (CG-10, docs/admin/onboarding-mechanics.md "Resync through a PR"): the Task's step, rendered from the chart and run
# against a local origin, with git push and curl recorded instead of made.
#   1. no stamp yet           -> a branch glidepath-resync-<version> with ONE added line, a PR opened, outcome=opened
#   2. a stamp from before    -> that one line replaced (one line changed), not a second one added
#   3. the same stamp already -> nothing pushed, outcome=already-stamped
#   4. the PR already open    -> nothing pushed, its URL reported, outcome=already-open
#   5. a file with no final newline -> the stamp is on its own line, the rest untouched
#   6. an unsafe version, a repository with no cicd.yaml -> the step fails before pushing anything
#   7. nothing pushes to the default branch; a default branch other than main is refused (the trigger would never fire)
#
# Usage: charts/glidepath-catalog/tests/propose_resync_test.sh      (needs helm, yq, jq, git)
set -u
cd "$(dirname "$0")/../../.."
fail=0
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
REAL_GIT="$(command -v git)"

helm template t charts/glidepath-catalog -f charts/glidepath-catalog/tests/values.example.yaml \
  --show-only templates/tasks/propose-resync.yaml > "$d/task.yaml" || { echo "FAIL render"; exit 1; }
yq '.spec.steps[] | select(.name == "propose-resync") | .script' "$d/task.yaml" > "$d/step.sh"
[[ -s "$d/step.sh" ]] || { echo "FAIL the step is not in the rendered Task"; exit 1; }
mkdir -p "$d/lib" "$d/bin"
cp catalog/lib/retry.sh "$d/lib/retry.sh"
printf 'github_app_installation_token() { echo test-token; }\n' > "$d/lib/github-app.sh"

# git: the clone comes from the local origin; a push is recorded (with the commit it would send), never made.
cat > "$d/bin/git" <<EOF
#!/usr/bin/env bash
case "\$1" in
  clone) exec "${REAL_GIT}" clone --quiet "file://\${ORIGIN}" "\${@: -1}" ;;
  push) "${REAL_GIT}" show HEAD -p --format='%s' > "\${DIFF}"; echo "push \$*" >> "\${CALLS}"; exit 0 ;;
  *) exec "${REAL_GIT}" "\$@" ;;
esac
EOF
cat > "$d/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "${CALLS}"
case "$*" in
  *"-X POST"*) echo '{"html_url":"https://github.com/o/shop/pull/42"}' ;;
  *) printf '%s\n' "${OPEN_PRS:-[]}" ;;
esac
EOF
chmod +x "$d/bin/git" "$d/bin/curl"

make_origin() { # <name> <cicd.yaml content, printf-escaped; empty: no file>
  local o="$d/origin-$1"
  rm -rf "$o"; mkdir -p "$o"
  [[ -n "${2-}" ]] && printf "$2" > "$o/cicd.yaml"
  printf 'readme\n' > "$o/README.md"
  "${REAL_GIT}" -C "$o" init -q -b main
  "${REAL_GIT}" -C "$o" add -A
  "${REAL_GIT}" -C "$o" -c user.name=t -c user.email=t@t.invalid commit -q -m base
  echo "$o"
}
run_step() { # <origin> <version> [extra env...]; sets out, rc, and the result files
  local origin="$1" version="$2"; shift 2
  : > "$d/calls"; : > "$d/diff"; rm -f "$d/res-url" "$d/res-outcome"
  out="$(env -i PATH="$d/bin:$PATH" HOME="$d" TMPDIR="$d" PLATFORM_LIB="$d/lib" CALLS="$d/calls" DIFF="$d/diff" ORIGIN="$origin" \
    GITHUB_TOKEN_BROKER_URL=http://broker.invalid GIT_URL=https://github.com/o/shop VERSION="$version" INITIATOR=admin \
    RESULT_PR_URL="$d/res-url" RESULT_OUTCOME="$d/res-outcome" "$@" bash "$d/step.sh" 2>&1)"
  rc=$?
}
pushes() { grep -c '^push ' "$d/calls"; }
check() { # <label> <condition's rc>
  if [[ "$2" != 0 ]]; then echo "FAIL $1. rc=${rc} out: $(tail -4 <<<"$out") diff: $(head -12 "$d/diff" 2>/dev/null)"; fail=1; fi
}

# 1. no stamp yet: one added line, one PR.
o="$(make_origin fresh 'name: shop\npipelines: {}\n')"
run_step "$o" 0.16.0
[[ $rc == 0 && "$(pushes)" == 1 ]]; check "fresh: opened" $?
grep -qE 'glidepath-resync-[0-9a-f]{12}$' "$d/calls"; check "fresh: pushes a digest-keyed branch" $?
[[ "$(grep -c '^+[^+]' "$d/diff")" == 1 && "$(grep -c '^-[^-]' "$d/diff")" == 0 ]] && grep -q '^+# glidepath-resync: 0.16.0$' "$d/diff"; check "fresh: exactly one added line" $?
[[ "$(cat "$d/res-url")" == "https://github.com/o/shop/pull/42" && "$(cat "$d/res-outcome")" == opened ]]; check "fresh: results" $?
grep -q -- '-X POST' "$d/calls"; check "fresh: the PR call is made" $?

# 2. an earlier stamp: replaced in place.
o="$(make_origin older 'name: shop\n# glidepath-resync: 0.15.0\npipelines: {}\n')"
run_step "$o" 0.16.0
[[ $rc == 0 && "$(pushes)" == 1 ]]; check "older stamp: opened" $?
[[ "$(grep -c '^+[^+]' "$d/diff")" == 1 && "$(grep -c '^-[^-]' "$d/diff")" == 1 ]] && grep -q '^-# glidepath-resync: 0.15.0$' "$d/diff" && grep -q '^+# glidepath-resync: 0.16.0$' "$d/diff"; check "older stamp: one line replaced, none added" $?

# 3. the same stamp: nothing to do, and no PR.
o="$(make_origin same 'name: shop\n# glidepath-resync: 0.16.0\n')"
run_step "$o" 0.16.0
[[ $rc == 0 && "$(pushes)" == 0 && "$(cat "$d/res-outcome")" == already-stamped && ! -s "$d/res-url" ]]; check "same stamp: nothing proposed" $?
! grep -q -- '-X POST' "$d/calls"; check "same stamp: no PR call" $?

# 4. the PR is already open: its URL, no push.
o="$(make_origin open 'name: shop\n')"
run_step "$o" 0.16.0 OPEN_PRS='[{"html_url":"https://github.com/o/shop/pull/7"}]'
[[ $rc == 0 && "$(pushes)" == 0 && "$(cat "$d/res-outcome")" == already-open && "$(cat "$d/res-url")" == "https://github.com/o/shop/pull/7" ]]; check "already open: reported, nothing pushed" $?

# 5. no final newline: the stamp gets its own line, nothing else changes.
o="$(make_origin nonl 'name: shop')"
run_step "$o" 1.0.0+build.5
[[ $rc == 0 && "$(pushes)" == 1 ]]; check "no final newline: opened" $?
grep -q '^+# glidepath-resync: 1.0.0+build.5$' "$d/diff"; check "no final newline: the stamp is its own line" $?
b1="$(grep -o 'glidepath-resync-[0-9a-f]*$' "$d/calls")"
run_step "$(make_origin nonl2 'name: shop')" 1.0.0-build.5
b2="$(grep -o 'glidepath-resync-[0-9a-f]*$' "$d/calls")"
[[ -n "$b1" && -n "$b2" && "$b1" != "$b2" ]]; check "1.0.0+build.5 and 1.0.0-build.5 get different branches" $?
run_step "$(make_origin nonl3 'name: shop')" 1..2
[[ $rc == 0 && "$(pushes)" == 1 ]]; check "a label git would refuse in a ref name (1..2) still works" $?

# 6. refusals push nothing.
o="$(make_origin ok 'name: shop\n')"
for bad in 'x;y' 'a/b' '$(id)' '-x' 'a b' ''; do
  run_step "$o" "$bad"
  [[ $rc != 0 && "$(pushes)" == 0 ]]; check "unsafe version '${bad}' refused" $?
done
o="$(make_origin nocicd '')"
run_step "$o" 0.16.0
[[ $rc != 0 && "$(pushes)" == 0 && "$out" == *"no cicd.yaml"* ]]; check "no cicd.yaml: refused" $?

# 6b. a default branch other than main: the trigger would never fire, so nothing is proposed.
o="$(make_origin master 'name: shop\n')"
"${REAL_GIT}" -C "$o" branch -m master
run_step "$o" 0.16.0
[[ $rc != 0 && "$(pushes)" == 0 && "$out" == *"only fires on a push to main"* ]]; check "default branch master: refused" $?

# 7. no push ever names the default branch.
if grep -hE '^push ' "$d/calls" | grep -qE ' main$'; then echo "FAIL a push named main"; fail=1; fi

(( fail == 0 )) && echo "propose-resync: all cases pass"
exit "$fail"
