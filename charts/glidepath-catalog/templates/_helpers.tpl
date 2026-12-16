{{/*
glidepath-catalog.labels - the standard Kubernetes-recommended label set
(app.kubernetes.io/*, for generic tooling interop: kubectl, Lens, ArgoCD's own resource
tree, etc.) plus this platform's own hangar.io/component marker. Every resource in
this chart includes this via `{{- include "glidepath-catalog.labels" . | nindent 4 }}`
under its own metadata.labels, then adds any resource-specific labels
(hangar.io/catalog, hangar.io/stub) alongside it - see docs/admin/naming-conventions.md.
*/}}
{{- define "glidepath-catalog.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: glidepath
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
hangar.io/component: catalog
{{- end -}}

{{- /*
glidepath-catalog.awsCredentials: bash for a cloud deploy step. Defines aws_credentials ROLE_NAME, which exports a web
identity for the IAM role ROLE_NAME: there is no stored key. Since 2026-10-16 (phase 4 of the deploy federation) the
app-secrets access key is no longer a fallback for Lambda, and ECS never had one under web identity.

The caller names the role, the one Airframe's target created for what it deploys:
  - deploy-lambda: aws_credentials "glidepath-deploy-${FUNCTION_NAME:0:47}"   (AwsLambdaTarget deploy-role.yaml)
  - deploy-ecs:    aws_credentials "glidepath-deploy-ecs-${SERVICE:0:43}"     (AwsEcsTarget deploy-role.yaml)
(the same cuts as the compositions: IAM role names stop at 64 characters).

It needs:
  - the namespace has the ConfigMap glidepath-cloud-identity (glidepath-app renders it once the fleet's clusters.yaml
    names an AWS account), mounted at /var/run/glidepath-cloud-identity;
  - the projected token at /var/run/secrets/aws-web-identity/token (audience sts.amazonaws.com) belongs to the
    ServiceAccount glidepath-cloud-deployer: the deploy stage runs this task as that ServiceAccount
    (taskRunSpecs). A run still on pipeline-runner gets a token AWS would refuse, so it is not used;
  - a role name.
The AWS CLI exchanges the token for a session itself.

If one is missing, or STS refuses the role (not created yet, or nothing the platform's targets manage), the step fails
and says which, with the fix.
*/ -}}
{{- /*
glidepath-catalog.releaseImagePin - bash function release_image_pin MANIFEST SOURCE_REPO DIGEST (ADR-0029). With
promotion.pinDigest on, writes release.image.digest and release.image.source; off, deletes them, so a release file
never keeps a digest from an earlier release under a newer tag. DIGEST must be sha256:<64 hex> when pinning.
*/ -}}
{{- define "glidepath-catalog.releaseImagePin" -}}
release_image_pin() {
  local manifest="$1" source_repo="$2" digest="$3"
{{- if .Values.promotion.pinDigest }}
  if [[ ! "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    echo "error: promotion.pinDigest is on but the image digest is '${digest}', not sha256:<hex> - resolve-image-ref could not read it from the registry" >&2
    return 1
  fi
  PIN_DIGEST="${digest}" PIN_SOURCE="${source_repo}" yq -i -e '.release.image.digest = strenv(PIN_DIGEST) | .release.image.source = strenv(PIN_SOURCE)' "${manifest}"
{{- else }}
  yq -i 'del(.release.image.digest, .release.image.source)' "${manifest}"
{{- end }}
}
{{- end -}}

{{- define "glidepath-catalog.awsCredentials" -}}
aws_token_subject() {
  local payload
  payload="$(cut -d. -f2 "$1" | tr '_-' '/+')"
  while (( ${#payload} % 4 )); do payload="${payload}="; done
  base64 -d <<<"${payload}" 2>/dev/null | jq -r '.sub // ""'
}
aws_credentials() {
  local role_name="${1:-}"
  local token=/var/run/secrets/aws-web-identity/token
  local account_file=/var/run/glidepath-cloud-identity/awsAccountId
  local doc="see docs/admin/cloud-deploy-identity.md"
  if [[ ! -s "${account_file}" ]]; then
    echo "error: no AWS account for cloud deploys in this namespace (ConfigMap glidepath-cloud-identity): the cluster's clusters.yaml entry needs aws.accountId - ${doc}." >&2
    return 1
  fi
  if [[ ! -s "${token}" ]] || [[ "$(aws_token_subject "${token}")" != system:serviceaccount:*:glidepath-cloud-deployer ]]; then
    echo "error: this step is not running as glidepath-cloud-deployer, the only identity AWS trusts for a deploy: the run's taskRunSpecs must give it to this task (a promote flow picks this up at the next onboarding resync) - ${doc}." >&2
    return 1
  fi
  if [[ -z "${role_name}" || "${role_name}" == "glidepath-deploy-" || "${role_name}" == "glidepath-deploy-ecs-" ]]; then
    echo "error: no deploy role name (empty function or service name) - ${doc}." >&2
    return 1
  fi
  export AWS_ROLE_ARN="arn:aws:iam::$(cat "${account_file}"):role/${role_name}"
  export AWS_WEB_IDENTITY_TOKEN_FILE="${token}"
  export AWS_ROLE_SESSION_NAME="$(printf 'glidepath-%s' "${TASKRUN_NAME:-deploy}" | cut -c1-64)"
  if ! aws sts get-caller-identity >/dev/null 2>/tmp/aws-assume-error; then
    echo "error: could not assume ${AWS_ROLE_ARN}: $(tail -1 /tmp/aws-assume-error). The cloud target (AwsLambdaTarget / AwsEcsTarget) creates this role; check its <target>-deploy Role is Ready - ${doc}." >&2
    return 1
  fi
  echo "credentials: assuming ${AWS_ROLE_ARN} (web identity, no stored key)"
}
{{- end -}}

{{- /*
glidepath-catalog.guardrails: the effective release-guardrail registry as a JSON list - .Values.releaseGuardrails
with each entry's `required` resolved (default true; .Values.releaseGuardrailOverrides.<name>.required wins; a stub
is always "required" because its check is always green and the field means nothing to it). sast and provenance
refuse required: false here, so no cluster can render a catalog that advises on the image's integrity. The itsm
entry's status follows .Values.itsm.provider (stub while none: the gate is then the loud stub whatever the registry
says). Every
consumer of the registry ranges over this (fromJsonArray), never over .Values.releaseGuardrails directly, so the
override map and the refusal apply everywhere at once (docs/admin/release-guardrails.md).
Change kinds (CG-2, hangar specs/plans/change-aware-release-gates.md section 6): each entry also gets `kinds`, the
class x kind matrix row resolved from glidepath-catalog.kindDefaults with the entry's own `kinds` map on top, and
glidepath-catalog.kindLocks refuses a row that would weaken an image release. The gate Pipelines read it (CG-3,
glidepath-catalog.gatePlan), and the release-guardrails ConfigMap publishes it. An entry's optional `narrow`
(glidepath-catalog.gateNarrow) names the facts of a classification that turn one of its `run` kinds into n/a.
*/ -}}
{{- define "glidepath-catalog.guardrails" -}}
{{- $out := list -}}
{{- $overrides := .Values.releaseGuardrailOverrides | default dict -}}
{{- $cc := eq (include "glidepath-catalog.clearanceChecks" .) "true" -}}
{{- /* Every override key and every registry entry is checked, including those this cluster leaves out (the other
clearanceChecks form) and the image-promotion entry added below, so a bad row fails here, not on the day it applies. */ -}}
{{- range $name, $o := $overrides -}}
{{- range (list "kinds" "narrow") -}}
{{- if and (kindIs "map" $o) (hasKey $o .) -}}
{{- fail (printf "releaseGuardrailOverrides.%s.%s: a gate's change kinds are set in the registry entry, not per cluster - only `required` can be overridden here (docs/admin/release-guardrails.md, \"Change kinds\")" $name .) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- range .Values.releaseGuardrails -}}
{{- $r := deepCopy . -}}
{{- $_ := set $r "kinds" (include "glidepath-catalog.gateKinds" $r | fromJson) -}}
{{- $_ := set $r "narrow" (include "glidepath-catalog.gateNarrow" $r | fromJson) -}}
{{- include "glidepath-catalog.kindLocks" $r -}}
{{- end -}}
{{- range .Values.releaseGuardrails -}}
{{- /* An entry with `clearanceChecks: true` exists only where Clearance's App reports the agent checks; one with
`clearanceChecks: false` (the Glidepath agent-gates- fallback) only where it does not (C-7). */ -}}
{{- if or (not (hasKey . "clearanceChecks")) (eq .clearanceChecks $cc) -}}
{{- $g := deepCopy . -}}
{{- $required := true -}}
{{- if hasKey $g "required" }}{{ $required = $g.required }}{{ end -}}
{{- $o := index $overrides $g.name -}}
{{- if and $o (kindIs "map" $o) (hasKey $o "required") }}{{ $required = index $o "required" }}{{ end -}}
{{- $_ := set $g "kinds" (include "glidepath-catalog.gateKinds" $g | fromJson) -}}
{{- $_ := set $g "narrow" (include "glidepath-catalog.gateNarrow" $g | fromJson) -}}
{{- if and (eq $g.name "itsm") (hasKey $.Values "itsm") }}{{ $_ := set $g "status" (ternary "stub" "real" (eq ($.Values.itsm.provider | default "none") "none")) }}{{ end -}}
{{- if eq ($g.status | default "real") "stub" }}{{ $required = true }}{{ end -}}
{{- if and (not $required) (has $g.name (list "sast" "provenance")) -}}
{{- fail (printf "releaseGuardrails: %s cannot be required: false - it verifies the image's integrity and must enforce, not advise (docs/admin/release-guardrails.md)" $g.name) -}}
{{- end -}}
{{- $_ := set $g "required" $required -}}
{{- $out = append $out $g -}}
{{- end -}}
{{- end -}}
{{- /* ADR-0029 phase 3: with promotion on, the promote pipeline's check is a required gate. It is not a
releaseGuardrails entry because nothing delivers a .tekton file for it (the fan-in starts it), and with promotion
off no PR would ever get the check and every merge would read as a bypass. */ -}}
{{- if .Values.promotion.enabled -}}
{{- $ip := dict "name" "image-promotion" "description" "The release image copied by digest to the Flight registry with its signatures and attestations, and a promotion attestation for this release" "status" "real" "class" "integrity" "required" true "targets" (list "k8s-rollout") "kinds" (dict "config" "n/a") -}}
{{- $_ := set $ip "kinds" (include "glidepath-catalog.gateKinds" $ip | fromJson) -}}
{{- $_ := set $ip "narrow" dict -}}
{{- $out = append $out $ip -}}
{{- end -}}
{{- range $out }}{{ include "glidepath-catalog.kindLocks" . }}{{ end -}}
{{- $out | toJson -}}
{{- end -}}

{{- /*
glidepath-catalog.changeKinds: the change kinds glidepath-api's classifier returns (api/internal/changekind), highest
precedence first, as a JSON array. glidepath-catalog.kindValues: what a gate does for one kind.
*/ -}}
{{- define "glidepath-catalog.changeKinds" -}}["image-release","rollback","config","no-op"]{{- end -}}
{{- define "glidepath-catalog.kindValues" -}}["run","advisory","n/a"]{{- end -}}

{{- /*
glidepath-catalog.narrowReasons (CG-3): the facts of a classification a registry entry's `narrow` may name, as a JSON object
{ <reason>: <what it means> }. Each is evaluated by glidepath-catalog.applicabilityJq from the classification glidepath-api
stored (never from the PR's text), and holds only when the classification carries the fact: an answer without it never
narrows.
  no-values-file  no environment of the change has a values, release or base file among its changed files (the classifier's
                  envs[].fileClasses, changekind 2): the values gate's own trigger predicate, read from the classification
  unprotected-environment  (CG-6) every environment of the change is known not to be protected (envs[].protected is false for
                  each). The classify step adds that fact to the classification it was given, through files/lib/protection.sh;
                  it is never stored by glidepath-api. Unknown counts as protected: no fact, no narrowing.
*/ -}}
{{- define "glidepath-catalog.narrowReasons" -}}
{{- dict "no-values-file" "no values, release or base file changed" "unprotected-environment" "not a protected environment" | toJson -}}
{{- end -}}

{{- /*
glidepath-catalog.gateNarrow (CG-3): one registry entry's `narrow`, validated, as JSON { <kind>: [<reason>...] } ({} when it has
none). narrow is the only way a gate goes from run to n/a on facts of the classification rather than on its kind alone (the
values gate on a config change that touches no values file). The refusals: narrow is a map of a change kind to a non-empty list
of known reasons (glidepath-catalog.narrowReasons); never image-release (no gate is n/a for an image release); only a kind whose
row is `run` (narrowing goes from run to n/a, never from advisory); never sast or provenance (they verify the image's and the
change's integrity). Takes the entry with its `kinds` row resolved.
*/ -}}
{{- define "glidepath-catalog.gateNarrow" -}}
{{- $out := dict -}}
{{- if hasKey . "narrow" -}}
{{- $reasons := include "glidepath-catalog.narrowReasons" . | fromJson -}}
{{- $kinds := include "glidepath-catalog.changeKinds" . | fromJsonArray -}}
{{- if not (kindIs "map" .narrow) }}{{ fail (printf "releaseGuardrails: %s.narrow must be a map of <kind>: [<reason>...] (docs/admin/release-guardrails.md, \"Change kinds\")" .name) }}{{ end -}}
{{- if and (gt (len .narrow) 0) (has .name (list "sast" "provenance")) -}}
{{- fail (printf "releaseGuardrails: %s cannot narrow - it verifies integrity on every change it applies to (docs/admin/release-guardrails.md, \"Change kinds\")" .name) -}}
{{- end -}}
{{- range $k, $list := .narrow -}}
{{- if not (has $k $kinds) }}{{ fail (printf "releaseGuardrails: %s.narrow: %q is not a change kind - one of %s (docs/admin/release-guardrails.md, \"Change kinds\")" $.name $k (join ", " $kinds)) }}{{ end -}}
{{- if eq $k "image-release" }}{{ fail (printf "releaseGuardrails: %s.narrow.image-release: no gate is n/a for an image release (docs/admin/release-guardrails.md, \"Change kinds\")" $.name) }}{{ end -}}
{{- if ne (index $.kinds $k) "run" }}{{ fail (printf "releaseGuardrails: %s.narrow.%s: narrowing turns run into n/a, and %s is %s for %s (docs/admin/release-guardrails.md, \"Change kinds\")" $.name $k $.name (index $.kinds $k) $k) }}{{ end -}}
{{- if or (not (kindIs "slice" $list)) (eq (len $list) 0) }}{{ fail (printf "releaseGuardrails: %s.narrow.%s must be a non-empty list of reasons - one of %s (docs/admin/release-guardrails.md, \"Change kinds\")" $.name $k (join ", " (keys $reasons | sortAlpha))) }}{{ end -}}
{{- range $list -}}
{{- if not (and (kindIs "string" .) (hasKey $reasons .)) }}{{ fail (printf "releaseGuardrails: %s.narrow.%s: %q is not a narrowing reason - one of %s (docs/admin/release-guardrails.md, \"Change kinds\")" $.name $k (toString .) (join ", " (keys $reasons | sortAlpha))) }}{{ end -}}
{{- end -}}
{{- $_ := set $out $k $list -}}
{{- end -}}
{{- end -}}
{{- $out | toJson -}}
{{- end -}}

{{- /*
glidepath-catalog.kindDefaults: the class defaults of the class x kind matrix, as JSON { <class>: { <kind>: <value> } }.
In the chart, not values: a cluster cannot change what "content" means. content judges the image, so a rollback to an
eligible earlier image only advises (ADR-0021 decision 8) and a change with no new image is n/a; integrity, process and
approval judge the change itself, so they run on every kind that changes something deployable. no-op changes nothing
deployable: n/a everywhere (agent-gates and the Clearance App's checks override it, they judge who opened the PR).
*/ -}}
{{- define "glidepath-catalog.kindDefaults" -}}
{{- $judgesChange := dict "image-release" "run" "rollback" "run" "config" "run" "no-op" "n/a" -}}
{{- dict "content" (dict "image-release" "run" "rollback" "advisory" "config" "n/a" "no-op" "n/a") "integrity" $judgesChange "process" $judgesChange "approval" $judgesChange | toJson -}}
{{- end -}}

{{- /*
glidepath-catalog.gateKinds: one registry entry's matrix row, as JSON { <kind>: run|advisory|n/a } for every kind: its
class's defaults with the entry's own `kinds` map on top. An unknown class, kind or value, or a `kinds` that is not a
map, fails the render. Takes the entry.
*/ -}}
{{- define "glidepath-catalog.gateKinds" -}}
{{- $defaults := include "glidepath-catalog.kindDefaults" . | fromJson -}}
{{- $kinds := include "glidepath-catalog.changeKinds" . | fromJsonArray -}}
{{- $values := include "glidepath-catalog.kindValues" . | fromJsonArray -}}
{{- if not (hasKey $defaults (toString .class)) -}}
{{- fail (printf "releaseGuardrails: %s has class %q - one of content, integrity, process, approval (docs/admin/release-guardrails.md)" .name (toString .class)) -}}
{{- end -}}
{{- $row := deepCopy (index $defaults .class) -}}
{{- if hasKey . "kinds" -}}
{{- if not (kindIs "map" .kinds) }}{{ fail (printf "releaseGuardrails: %s.kinds must be a map of <kind>: run|advisory|n/a (docs/admin/release-guardrails.md, \"Change kinds\")" .name) }}{{ end -}}
{{- range $k, $v := .kinds -}}
{{- if not (has $k $kinds) }}{{ fail (printf "releaseGuardrails: %s.kinds: %q is not a change kind - one of %s (docs/admin/release-guardrails.md, \"Change kinds\")" $.name $k (join ", " $kinds)) }}{{ end -}}
{{- if not (and (kindIs "string" $v) (has $v $values)) }}{{ fail (printf "releaseGuardrails: %s.kinds.%s: %q is not one of %s (docs/admin/release-guardrails.md, \"Change kinds\")" $.name $k (toString $v) (join ", " $values)) }}{{ end -}}
{{- $_ := set $row $k $v -}}
{{- end -}}
{{- end -}}
{{- $row | toJson -}}
{{- end -}}

{{- /*
glidepath-catalog.kindLocks: the refusals on a resolved entry's matrix row (spec section 6, "Locks"), beside the
required: false refusal above. An image release is judged by every gate: none may be n/a for it, and sast, provenance
and image-promotion (the image's integrity, and the Flight copy that is the release) must run, not advise. provenance
judges a rollback and a config change too (ADR-0021: a rollback is blocked on provenance; a config change has its own
variant), so it is never n/a for them. Renders nothing; fails the render on a violation.
*/ -}}
{{- define "glidepath-catalog.kindLocks" -}}
{{- if eq (index .kinds "image-release") "n/a" -}}
{{- fail (printf "releaseGuardrails: %s cannot be n/a for image-release - every gate judges an image release (docs/admin/release-guardrails.md, \"Change kinds\")" .name) -}}
{{- end -}}
{{- if and (has .name (list "sast" "provenance" "image-promotion")) (ne (index .kinds "image-release") "run") -}}
{{- fail (printf "releaseGuardrails: %s must be run for image-release - it verifies the image's integrity and must enforce, not advise (docs/admin/release-guardrails.md, \"Change kinds\")" .name) -}}
{{- end -}}
{{- if eq .name "provenance" -}}
{{- range (list "rollback" "config") -}}
{{- if eq (index $.kinds .) "n/a" }}{{ fail (printf "releaseGuardrails: provenance cannot be n/a for %s - the change still needs a signed or reviewed origin (docs/admin/release-guardrails.md, \"Change kinds\")" .) }}{{ end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /*
glidepath-catalog.applicability: what one gate does for one change kind, after `required` composes on top: "run",
"advisory" or "n/a". A gate whose row says run but whose effective entry is required: false runs its advisory copy
(spec section 6). A gate missing from the effective registry is "n/a" (it does not exist on this cluster).
Usage: {{ include "glidepath-catalog.applicability" (dict "root" . "gate" "sast" "kind" "config") }}
Per-app advisory (releaseGuardrailOverridesByApp) is not composed here: it is a runtime, per-app reading, as before.
*/ -}}
{{- define "glidepath-catalog.applicability" -}}
{{- if not (has .kind (include "glidepath-catalog.changeKinds" .root | fromJsonArray)) }}{{ fail (printf "glidepath-catalog.applicability: %q is not a change kind" .kind) }}{{ end -}}
{{- $a := "n/a" -}}
{{- range (include "glidepath-catalog.guardrails" .root | fromJsonArray) -}}
{{- if eq .name $.gate }}{{ $a = include "glidepath-catalog.entryApplicability" (dict "entry" . "kind" $.kind) }}{{ end -}}
{{- end -}}
{{- $a -}}
{{- end -}}

{{- /* glidepath-catalog.entryApplicability: the same for an already-resolved entry (dict "entry" <entry> "kind" <kind>). */ -}}
{{- define "glidepath-catalog.entryApplicability" -}}
{{- $a := index .entry.kinds .kind -}}
{{- ternary "advisory" $a (and (eq $a "run") (not .entry.required)) -}}
{{- end -}}

{{- /*
glidepath-catalog.guardrailMatrix: the document the release-guardrails ConfigMap publishes (templates/release-guardrails.yaml),
for glidepath-api and Tower to read the table the gate Pipelines were rendered from. JSON:
  { "v": 1, "kinds": [...], "values": [...],
    "gates": [ { name, class, status, required, targets?, check?, kinds: {<kind>: value}, effective: {<kind>: value},
                 narrow: {<kind>: [<reason>...]} } ],
    "narrowReasons": { <reason>: <meaning> },
    "advisoryByApp": { <app>: [<gate>...] } }
`kinds` is the registry row; `effective` is glidepath-catalog.applicability for every kind (required composed on top);
`narrow` the facts that turn an effective `run` into n/a at run time (glidepath-catalog.applicabilityJq).
advisoryByApp is releaseGuardrailOverridesByApp as gate lists (validated where the tasks render it).
*/ -}}
{{- define "glidepath-catalog.guardrailMatrix" -}}
{{- $gates := list -}}
{{- range (include "glidepath-catalog.guardrails" . | fromJsonArray) -}}
{{- $eff := dict -}}
{{- $e := . -}}
{{- range $k, $_v := .kinds }}{{ $_ := set $eff $k (include "glidepath-catalog.entryApplicability" (dict "entry" $e "kind" $k)) }}{{ end -}}
{{- $g := dict "name" .name "class" .class "status" (.status | default "real") "required" .required "kinds" .kinds "effective" $eff "narrow" (.narrow | default dict) -}}
{{- if .targets }}{{ $_ := set $g "targets" .targets }}{{ end -}}
{{- if .check }}{{ $_ := set $g "check" .check }}{{ end -}}
{{- $gates = append $gates $g -}}
{{- end -}}
{{- $byApp := dict -}}
{{- range $app, $m := (.Values.releaseGuardrailOverridesByApp | default dict) -}}
{{- if kindIs "map" $m }}{{ $_ := set $byApp $app (keys $m | sortAlpha) }}{{ end -}}
{{- end -}}
{{- dict "v" 1 "kinds" (include "glidepath-catalog.changeKinds" . | fromJsonArray) "values" (include "glidepath-catalog.kindValues" . | fromJsonArray) "gates" $gates "narrowReasons" (include "glidepath-catalog.narrowReasons" . | fromJson) "advisoryByApp" $byApp | toJson -}}
{{- end -}}

{{- /*
glidepath-catalog.applicabilityJq (CG-3, docs/admin/release-guardrails.md "Change kinds"): jq definitions, shared by the
classify-change StepAction and comment-pr-check-result, for what each gate does for one classification. Inputs: a gate of the
release-guardrails matrix (glidepath-catalog.guardrailMatrix) and glidepath-api's classification of the PR head.
  judged_kind($c)    the kind the gates judge: the classification's kind, except that an unknown kind, and a config change whose
                     images only a render can show (renderCheck: required, a config change or a rollback), are judged as an
                     image release (fail closed: the
                     render backstop of spec section 5.4 is not built, so nothing gets lighter treatment on that doubt)
  facts_hold($r; $c) whether narrowing reason $r (glidepath-catalog.narrowReasons) holds for $c; false when $c lacks the fact
  gate_plan($g; $c)  {a: run|advisory|n/a, why}: the gate's effective value for the judged kind, then, only from run and only for
                     the classification's own kind, n/a when one of the gate's `narrow` reasons for that kind holds. why is
                     "kind:<kind>" (n/a by the row), a narrowing reason, "render-check" (judged as an image release) or "".
*/ -}}
{{- define "glidepath-catalog.applicabilityJq" -}}
def judged_kind($c):
  if (($c.kind // "") | IN("image-release", "rollback", "config", "no-op") | not) then "image-release"
  elif $c.renderCheck == "required" then "image-release"
  else $c.kind end;
def facts_hold($r; $c):
  ($c.envs // []) as $envs
  | if $r == "no-values-file" then
      ($envs | length) > 0 and all($envs[]; (.fileClasses | type) == "array")
      and ([$envs[].fileClasses[]] | index("values") | not)
    elif $r == "unprotected-environment" then
      ($envs | length) > 0 and all($envs[]; .protected == false)
    else false end;
def gate_plan($g; $c):
  judged_kind($c) as $k
  | (($g.effective // {})[$k] // "run") as $a
  | if $a == "run" and $k == $c.kind then
      ([(($g.narrow // {})[$k] // [])[] | select(. as $r | facts_hold($r; $c))] | first) as $r
      | if $r != null then {a: "n/a", why: $r} else {a: "run", why: ""} end
    elif $a == "n/a" then {a: "n/a", why: ("kind:" + $k)}
    else {a: $a, why: (if $k != $c.kind then "render-check" else "" end)} end;
{{- end -}}

{{- /*
glidepath-catalog.naEnv (CG-4): the env a reader of a PR head's change kind needs (docs/admin/release-guardrails.md "Change kinds",
spec section 6.3), as step `env` entries: the release-guardrails matrix this catalog rendered, the jq definitions that evaluate it
(glidepath-catalog.applicabilityJq), and glidepath-api's URL. As env vars, not script text: a Task's scripts share one argument
that Linux caps (tests/task_script_size_test.py). Used with glidepath-catalog.naLookup.
*/ -}}
{{- define "glidepath-catalog.naEnv" -}}
- name: GUARDRAIL_MATRIX
  value: {{ include "glidepath-catalog.guardrailMatrix" . | quote }}
- name: APPLICABILITY_JQ
  value: {{ include "glidepath-catalog.applicabilityJq" . | quote }}
- name: CLASSIFICATION_API_URL
  value: {{ .Values.changeClassification.apiUrl | quote }}
{{- end -}}

{{- /*
glidepath-catalog.naLookup (CG-4): the shell function every reader of the gates uses to learn what a PR head's change kind makes of
each gate (spec section 6.3). na_lookup <app> <pr> <head> asks glidepath-api for the head's stored classification (GET: it never
computes one here) and evaluates the matrix with the gate_plan the Pipelines used. It sets
  NA_SOURCE    api, or fallback when glidepath-api did not answer a classification of exactly that head
  NA_RAW_KIND  the classification's own kind ("" on fallback)
  NA_KIND      the kind the gates judged (judged_kind: an unknown kind and a config change needing a render check are an image
               release); image-release on fallback
  NA_GATES     the gates that are n/a for it, space separated ("" on fallback); gates another App reports are never n/a here
  NA_NOTE      why it fell back
and na_json prints NA_GATES as a JSON array, for jq's $na (neutralOkJq).
Fail closed: with no answer nothing is n/a and the kind is image-release, the behaviour before change kinds. Needs
glidepath-catalog.naEnv's variables and NA_TOKEN_PATH (a ServiceAccount token glidepath-api accepts).
*/ -}}
{{- define "glidepath-catalog.naLookup" -}}
na_json() { jq -Rnc --arg s "${NA_GATES:-}" '$s | split(" ") | map(select(. != ""))'; }
na_lookup() {
  NA_SOURCE=fallback; NA_RAW_KIND=""; NA_KIND=image-release; NA_GATES=""; NA_NOTE=""
  local out code plan
  [[ -r "${NA_TOKEN_PATH:-}" && -n "${CLASSIFICATION_API_URL:-}" ]] || { NA_NOTE="no token or URL to ask glidepath-api with"; return 0; }
  out="$(mktemp)"
  code="$(curl --silent --max-time 20 --retry 2 --retry-connrefused -o "${out}" -w '%{http_code}' \
    -H "Authorization: Bearer $(cat "${NA_TOKEN_PATH}")" -H "Accept: application/json" \
    "${CLASSIFICATION_API_URL}/v1/apps/$1/pulls/$2/classification?head=$3")" || code=000
  plan=""
  if [[ "${code}" == 200 ]]; then
    printf '%s\n' "${APPLICABILITY_JQ}" > "${out}.jq"
    cat >> "${out}.jq" <<'JQ'
select(.head == $h and (.kind | type) == "string") as $c
| {raw: $c.kind, kind: judged_kind($c),
   na: [$m.gates[] | select(.check == null and (gate_plan(.; $c).a == "n/a")) | .name]}
JQ
    plan="$(jq -c --argjson m "${GUARDRAIL_MATRIX}" --arg h "$3" -f "${out}.jq" < "${out}" 2>/dev/null)"
  fi
  rm -f "${out}" "${out}.jq"
  if [[ -z "${plan}" ]]; then NA_NOTE="glidepath-api gave no classification of ${3:0:12} (HTTP ${code})"; return 0; fi
  NA_SOURCE=api; NA_RAW_KIND="$(jq -r .raw <<<"${plan}")"; NA_KIND="$(jq -r .kind <<<"${plan}")"; NA_GATES="$(jq -r '.na | join(" ")' <<<"${plan}")"
}
{{- end -}}

{{- /*
glidepath-catalog.gatePlan (CG-3): which paths one gate's Pipeline needs, from its effective matrix row, as JSON
{ "run": bool, "advisory": bool, "na": bool, "required": bool }. run/advisory: some kind gives that value (the hard tasks, the
-advisory copies); na: some kind is n/a or the entry narrows (the not-applicable task). A gate missing from this cluster's
registry runs (its Pipeline exists, and the classify step answers run for it).
Usage: {{ include "glidepath-catalog.gatePlan" (dict "root" . "gate" "sast") | fromJson }}
*/ -}}
{{- define "glidepath-catalog.gatePlan" -}}
{{- $p := dict "run" true "advisory" false "na" false "required" true -}}
{{- range (include "glidepath-catalog.guardrails" .root | fromJsonArray) -}}
{{- if eq .name $.gate -}}
{{- $e := . -}}
{{- $vals := list -}}
{{- range $k, $_v := .kinds }}{{ $vals = append $vals (include "glidepath-catalog.entryApplicability" (dict "entry" $e "kind" $k)) }}{{ end -}}
{{- $p = dict "run" (has "run" $vals) "advisory" (has "advisory" $vals) "na" (or (has "n/a" $vals) (gt (len (.narrow | default dict)) 0)) "required" .required -}}
{{- end -}}
{{- end -}}
{{- $p | toJson -}}
{{- end -}}

{{- /*
glidepath-catalog.applicabilityWhen (CG-3): the `when` of a gate Pipeline task on its classify result. Usage:
{{ include "glidepath-catalog.applicabilityWhen" (dict "from" "extract-promoted-image" "values" (list "run")) }}
*/ -}}
{{- define "glidepath-catalog.applicabilityWhen" -}}
- { input: $(tasks.{{ .from }}.results.applicability), operator: in, values: [{{ range $i, $v := .values }}{{ if $i }}, {{ end }}{{ $v | quote }}{{ end }}] }
{{- end -}}


{{- /*
glidepath-catalog.clearanceChecks (C-7): "true" when Clearance's GitHub App reports the agent-identity and agent-scope
checks that replace Glidepath's `agent-gates-` check - agentGates.clearanceUrl is set AND agentGates.clearanceChecks is
on. Anything else is "false": the cluster keeps the `agent-gates-` check (the without-Clearance guardrail).
*/ -}}
{{- define "glidepath-catalog.clearanceChecks" -}}
{{- $a := .Values.agentGates | default dict -}}
{{- ternary "true" "false" (and (not (empty $a.clearanceUrl)) (eq (toString (default false $a.clearanceChecks)) "true")) -}}
{{- end -}}

{{- /*
glidepath-catalog.externalChecks (C-7): the effective registry's gates whose check run is posted by another App, as a
JSON object { <gate>: "<exact check-run name>" }. Every reader matches these by the exact name; any other gate is
"<PaC application name> / <gate>-" (pacAppNames). {} on a cluster that has none.
*/ -}}
{{- define "glidepath-catalog.externalChecks" -}}
{{- $m := dict -}}
{{- range (include "glidepath-catalog.guardrails" . | fromJsonArray) -}}
{{- if .check }}{{ $_ := set $m .name .check }}{{ end -}}
{{- end -}}
{{- $m | toJson -}}
{{- end -}}

{{- /*
glidepath-catalog.checkMatchJq (C-7): the jq condition (inside select(...)) that picks a gate's check runs by name.
Needs $apps (pacAppNames), $ext (externalChecks) and $g (the gate) bound by the caller's jq invocation.
*/ -}}
{{- define "glidepath-catalog.checkMatchJq" -}}
.name as $x | (if ($ext[$g] // null) != null then $x == $ext[$g] else any($apps[]; . + " / " + $g + "-" == $x) end)
{{- end -}}

{{- /*
glidepath-catalog.neutralOkJq: a neutral conclusion of another App's check (Clearance labels an AI-co-authored person's PR
`unattested`: a warning, never a failure) reads as success, as GitHub's own required-check evaluation treats neutral.
Applies only to the gates in $ext; a Glidepath gate's neutral is unchanged, except two "n/a: ..." ones. image-promotion's: the promotion
fan-in posts that on a PR that is not a release (comment-pr-check-result.yaml), and it is as satisfied as a green check. And a
gate's own, in orchestrated mode (gate-orchestrator's plan task posts a completed neutral "n/a: <change kind>" for a gate the change
makes not applicable, where a fanout gate's own n/a run is green): a neutral titled "n/a..." of a gate in $na, the array of the gates
glidepath-api's stored classification and the matrix make n/a for this head (na_json, from na_lookup's NA_GATES), reads as success.
Any other neutral of a Glidepath gate, and a neutral "n/a" of a gate the classification does not make n/a, stays neutral (not
satisfied). Needs $na bound (--argjson na "$(na_json)").
*/ -}}
{{- define "glidepath-catalog.neutralOkJq" -}}
(if .conclusion == "neutral" and ((($ext[$g] // null) != null and ((.output.title // "") | startswith("needs a person") | not)) or ($g == "image-promotion" and ((.output.title // "") | startswith("n/a"))) or ((($na // []) | index($g)) != null and ((.output.title // "") | startswith("n/a")))) then .conclusion = "success" else . end)
{{- end -}}

{{- /*
glidepath-catalog.needsPersonOkJq: the exception to neutralOkJq. Clearance's agent-scope check is neutral, titled "needs a person: <paths>",
on an agent's PR that changes something only a person may merge (the contract's `propose` class). That neutral is NOT success
to any reader: until a person merges the PR it is a pending decision, and Clearance replaces it with success when a person merged it, or
failure when an agent or bot did (internal/githubapp, docs/provenance-app.md). The one reader that runs at the moment of the merge,
detect-bypass-merge, may beat Clearance's replacement to the check list, so it reads that neutral as success when jq's $person is true
(the PR's merger is not a bot or an agents' login), and as the neutral it is otherwise. Chain it after neutralOkJq.
*/ -}}
{{- define "glidepath-catalog.needsPersonOkJq" -}}
(if .conclusion == "neutral" and ($ext[$g] // null) != null and ((.output.title // "") | startswith("needs a person")) and $person then .conclusion = "success" else . end)
{{- end -}}

{{- /*
glidepath-catalog.pacAppNames: the Pipelines-as-Code application names a gate's check run may carry, as a JSON array
of strings: pipelinesAsCode.applicationName (what PaC posts under now) first, then legacyApplicationNames. A gate's
check is "<name> / <gate>-"; readers match any of these, writers use only the first.
*/ -}}
{{- define "glidepath-catalog.pacAppNames" -}}
{{- prepend (.Values.pipelinesAsCode.legacyApplicationNames | default list) .Values.pipelinesAsCode.applicationName | uniq | toJson -}}
{{- end -}}

{{- /*
glidepath-catalog.gateRequired: "true" or "false" for one gate, from the effective registry above.
Usage: {{ $required := eq (include "glidepath-catalog.gateRequired" (dict "root" . "gate" "qa")) "true" }}
A gate missing from the registry is "true" (nothing has made it advisory).
*/ -}}
{{- define "glidepath-catalog.gateRequired" -}}
{{- $required := true -}}
{{- range (include "glidepath-catalog.guardrails" .root | fromJsonArray) -}}
{{- if eq .name $.gate }}{{ $required = .required }}{{ end -}}
{{- end -}}
{{- ternary "true" "false" $required -}}
{{- end -}}

{{- /*
glidepath-catalog.advisoryGatesByApp (2026-10-28): bash functions for .Values.releaseGuardrailOverridesByApp, the
per-app form of releaseGuardrailOverrides ({ <app>: { <gate>: { required: false } } }, admin-owned like the
per-cluster map). Include it once at the top of a step script; it defines
  advisory_gates_for_app <app>          prints the gates advisory for that app only, space-separated ("" otherwise)
  gate_advisory_for_app <app> <gate>    exit 0 when <gate> is advisory for <app>
Per-app advisory is narrower than per-cluster: the gate still runs as a hard check and posts its real verdict (red
stays red - the findings are real), it just does not hold that app's release. So it is read only where a
required-gate set is computed at runtime for a known app (the promotion fan-in, promote PROM-03, the bypass
detectors, the PR body's table, the ruleset script); the gate Pipelines' hard/advisory variant (gateRequired) is a
render-time, per-cluster choice and stays as it is. Refusals mirror glidepath-catalog.guardrails: sast and
provenance (the image's integrity) and image-promotion (the Flight copy is the release) can never be advisory, an
app is a plain gitops-<app> name, a gate must be in the registry, and only required: false is accepted (a per-app
override cannot make a gate stricter than its cluster: the hard/advisory variant is chosen per cluster). App and
gate names are validated here, so they are safe as bare case patterns and words in the rendered bash.
*/ -}}
{{- define "glidepath-catalog.advisoryGatesByApp" -}}
{{- $byApp := .Values.releaseGuardrailOverridesByApp | default dict -}}
{{- if not (kindIs "map" $byApp) }}{{ fail "releaseGuardrailOverridesByApp must be a map of <app>: { <gate>: { required: false } } (docs/admin/release-guardrails.md)" }}{{ end -}}
{{- $known := list -}}
{{- range .Values.releaseGuardrails }}{{ $known = append $known .name }}{{ end -}}
# releaseGuardrailOverridesByApp (catalog values, _helpers.tpl glidepath-catalog.advisoryGatesByApp): gates that run
# and report for one app but do not hold its release.
advisory_gates_for_app() {
  case "${1:-}" in
{{- range $app, $gates := $byApp }}
{{- if not (regexMatch "^[a-z0-9][a-z0-9-]*$" $app) }}{{ fail (printf "releaseGuardrailOverridesByApp: %q is not an app name (the <app> of gitops-<app>: lowercase letters, digits and dashes) (docs/admin/release-guardrails.md)" $app) }}{{ end -}}
{{- if not (kindIs "map" $gates) }}{{ fail (printf "releaseGuardrailOverridesByApp.%s must be a map of <gate>: { required: false } (docs/admin/release-guardrails.md)" $app) }}{{ end -}}
{{- $advisory := list -}}
{{- range $gate, $o := $gates -}}
{{- if has $gate (list "sast" "provenance") }}{{ fail (printf "releaseGuardrailOverridesByApp.%s: %s cannot be required: false - it verifies the image's integrity and must enforce, not advise (docs/admin/release-guardrails.md)" $app $gate) }}{{ end -}}
{{- if eq $gate "image-promotion" }}{{ fail (printf "releaseGuardrailOverridesByApp.%s: image-promotion cannot be required: false - the Flight copy is what the release deploys (docs/admin/registries.md)" $app) }}{{ end -}}
{{- if not (has $gate $known) }}{{ fail (printf "releaseGuardrailOverridesByApp.%s: %q is not a gate in releaseGuardrails (docs/admin/release-guardrails.md)" $app $gate) }}{{ end -}}
{{- if not (and (kindIs "map" $o) (hasKey $o "required") (kindIs "bool" (index $o "required")) (not (index $o "required"))) -}}
{{- fail (printf "releaseGuardrailOverridesByApp.%s.%s: only { required: false } is supported - a per-app override can make a gate advisory for that app, never stricter than its cluster (docs/admin/release-guardrails.md)" $app $gate) -}}
{{- end -}}
{{- $advisory = append $advisory $gate -}}
{{- end }}
    {{ $app }}) echo "{{ join " " $advisory }}" ;;
{{- end }}
    *) echo "" ;;
  esac
}
gate_advisory_for_app() { [[ -n "${2:-}" && " $(advisory_gates_for_app "${1:-}") " == *" ${2} "* ]]; }
{{- end -}}

{{- /*
glidepath-catalog.itsmEnabled: "true" when a change-management provider is configured (.Values.itsm.provider is
servicenow or webhook), else "false". The lifecycle tasks (open-release-pr's change creation, bypass-merge-check's
itsm-implement, the outcome pipelines' itsm-close) and the real itsm gate render only when true.
*/ -}}
{{- define "glidepath-catalog.itsmEnabled" -}}
{{- $p := .Values.itsm.provider | default "none" -}}
{{- if or (eq $p "servicenow") (eq $p "webhook") }}true{{ else }}false{{ end -}}
{{- end -}}

{{- /* glidepath-catalog.itsmEnv: the env entries files/lib/itsm.sh reads, for a step's `env:` list.
The two URLs are emitted only when set: an env entry with `value: ""` is stored by the API server without its
value (omitempty), so Argo CD diffs it against the chart forever and the Task never leaves OutOfSync (seen live
2026-10-20 on hangar-dev: itsm-gate, itsm-change and open-release-pr, ITSM_SERVICENOW_URL under the webhook
provider). itsm.sh defaults an absent URL to empty, so the scripts read the same thing either way. */ -}}
{{- define "glidepath-catalog.itsmEnv" -}}
- name: ITSM_PROVIDER
  value: {{ .Values.itsm.provider | default "none" | quote }}
{{- with (.Values.itsm.servicenow.instanceUrl | default "" | toString) }}
- name: ITSM_SERVICENOW_URL
  value: {{ . | quote }}
{{- end }}
- name: ITSM_SERVICENOW_APPROVED_STATES
  value: {{ join "," (.Values.itsm.servicenow.approvedStates | default (list "-2" "-1")) | quote }}
{{- with (.Values.itsm.webhook.url | default "" | toString) }}
- name: ITSM_WEBHOOK_URL
  value: {{ . | quote }}
{{- end }}
- name: ITSM_CREDENTIALS_DIR
  value: /var/run/secrets/itsm
{{- end -}}

{{- /* glidepath-catalog.itsmVolume / itsmVolumeMount: the optional credentials Secret, for a Task's volumes and a step's volumeMounts. */ -}}
{{- define "glidepath-catalog.itsmVolume" -}}
- name: itsm-credentials
  secret:
    secretName: {{ .Values.itsm.credentialsSecret | default "itsm-credentials" }}
    optional: true
{{- end -}}
{{- define "glidepath-catalog.itsmVolumeMount" -}}
- name: itsm-credentials
  mountPath: /var/run/secrets/itsm
  readOnly: true
{{- end -}}

{{- /* glidepath-catalog.itsmLib: files/lib/itsm.sh, to splice into a step script after its `source` lines. */ -}}
{{- define "glidepath-catalog.itsmLib" -}}
{{ .Files.Get "files/lib/itsm.sh" }}
{{- end -}}

{{/*
Bash for the promote Task's steps (ADR-0029): release_pr_token OWNER REPO sets $token to a release-pr token from the
broker's /promoter-token (checks + pull_requests: write, contents: read on that gitops repo); gh_ calls the GitHub API
with it; check_run_start OWNER REPO SHA opens the image-promotion check run and writes its id to <work>/check-id.
*/}}
{{- define "glidepath-catalog.promoterGitHub" -}}
token=""
release_pr_token() {
  local raw
  raw="$(curl --silent --show-error --max-time 20 --retry 3 --retry-connrefused -w '\n%{http_code}' -X POST "${PROMOTER_TOKEN_URL}" \
    -H "Authorization: Bearer $(cat "${PROMOTER_TOKEN_FILE:-/var/run/secrets/promoter/token}")" -H "Content-Type: application/json" \
    -d "$(jq -n --arg o "$1" --arg r "$2" '{purpose: "release-pr", owner: $o, repo: $r}')")" || return 1
  [[ "${raw##*$'\n'}" == "200" ]] || { echo "promoter-token: ${raw}" >&2; return 1; }
  token="$(jq -r .token <<<"${raw%$'\n'*}")"
}
gh_() {
  curl --fail-with-body --silent --show-error --max-time 20 --retry 3 --retry-connrefused \
    -H "Authorization: Bearer ${token}" -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" "$@"
}
check_run_start() {
  local out
  out="$(gh_ -X POST "https://api.github.com/repos/$1/$2/check-runs" \
    -d "$(jq -n --arg sha "$3" --arg id "${RUN_NAME}" --arg n {{ printf "%s / image-promotion-" .Values.pipelinesAsCode.applicationName | squote }} \
      '{name: $n, head_sha: $sha, external_id: $id, status: "in_progress",
        output: {title: "Promoting to Flight", summary: "Copying the release image to Flight and verifying it."}}')")" || return 1
  jq -r .id <<<"${out}" > "${W}/check-id"
}
{{- end -}}

{{- /*
glidepath-catalog.flightPrunePlan: the bash of the flight-prune CronJob (retention/flight-prune-cronjob.yaml), after
promoterGitHub. Kept in one helper so tests/flight_prune_test.sh runs exactly what ships. Reads FLIGHT_READ_CONFIG
(the read-only docker config) and the env the CronJob sets.
*/ -}}
{{- define "glidepath-catalog.flightPrunePlan" -}}
api=https://api.github.com
# The read-only Flight credential's token, for the packages API (the registry and the API take the same token).
flight_api_token() {
  jq -r --arg h "${FLIGHT_HOST}" '.auths[$h].auth // empty' "${FLIGHT_READ_CONFIG:-/var/run/secrets/flight-read/config.json}" \
    | base64 -d 2>/dev/null | cut -d: -f2-
}
flight_packages() {
  local t; t="$(flight_api_token)"
  [[ -n "${t}" ]] || { echo "error: no ${FLIGHT_HOST} credential in flight-registry-read" >&2; return 1; }
  curl --fail-with-body --silent --show-error --max-time 30 --retry 3 -H "Authorization: Bearer ${t}" \
    -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" \
    "${api}/users/${FLIGHT_NAMESPACE}/packages?package_type=container&per_page=100" | jq -r '.[].name'
}
raw_() { gh_ -H "Accept: application/vnd.github.raw+json" "${api}/repos/${1}/contents/${2}?ref=${3}"; }
# The Flight tag and digest a release file pins, if it pins the Flight repository.
pinned() {
  yq -o=json '.release.image // {}' "$1" | jq -r --arg flight "$2" 'select(.repository == $flight) | .tag // empty, .digest // empty'
}
# Prints the keep list of one gitops repo, one tag or sha256 digest per line. Any read that fails returns 1, so the
# package is skipped: a list missing what runs now must never reach the workflow.
keep_list() {
  local repo="$1" flight="$2" head tree f n sha files pulls
  head="$(gh_ "${api}/repos/${repo}" | jq -er .default_branch)" || return 1
  tree="$(gh_ "${api}/repos/${repo}/git/trees/${head}?recursive=1")" || return 1
  [[ "$(jq -r .truncated <<<"${tree}")" != true ]] || { echo "${repo}: tree truncated" >&2; return 1; }
  # Release files on the default branch: what runs now.
  for f in $(jq -r '.tree[].path | select(test("^[^/]+/[^/]+/release\\.yaml$"))' <<<"${tree}"); do
    raw_ "${repo}" "${f}" "${head}" > /tmp/release.yaml || return 1
    pinned /tmp/release.yaml "${flight}"
  done
  # Release Records: what ran, and what Tower can roll back to. Every digest in a record is kept, not only the image's:
  # an extra one costs nothing.
  for f in $(jq -r '.tree[].path | select(test("^releases/[^/]+\\.ya?ml$"))' <<<"${tree}"); do
    raw_ "${repo}" "${f}" "${head}" > /tmp/record.yaml || return 1
    yq -r '.imageTag // ""' /tmp/record.yaml
    grep -oE 'sha256:[0-9a-f]{64}' /tmp/record.yaml || true
  done
  # Open release PRs: promoted, or about to be, and not merged yet.
  pulls="$(gh_ "${api}/repos/${repo}/pulls?state=open&per_page=100")" || return 1
  while read -r n sha; do
    [[ -n "${n}" ]] || continue
    files="$(gh_ "${api}/repos/${repo}/pulls/${n}/files?per_page=100")" || return 1
    for f in $(jq -r '.[].filename | select(test("^[^/]+/[^/]+/release\\.yaml$"))' <<<"${files}"); do
      raw_ "${repo}" "${f}" "${sha}" > /tmp/release.yaml || return 1
      pinned /tmp/release.yaml "${flight}"
    done
  done < <(jq -r '.[] | select(.head.ref | startswith("release-")) | select(.head.ref | startswith("release-record-") | not)
                  | "\(.number) \(.head.sha)"' <<<"${pulls}")
}
dispatch_token() {
  local raw
  raw="$(curl --silent --show-error --max-time 20 --retry 3 --retry-connrefused -w '\n%{http_code}' -X POST "${PROMOTER_TOKEN_URL}" \
    -H "Authorization: Bearer $(cat "${PROMOTER_TOKEN_FILE:-/var/run/secrets/promoter/token}")" -H "Content-Type: application/json" \
    -d '{"purpose":"dispatch"}')" || return 1
  [[ "${raw##*$'\n'}" == "200" ]] || { echo "promoter-token: ${raw}" >&2; return 1; }
  token="$(jq -r .token <<<"${raw%$'\n'*}")"
}
# Starts the prune workflow for one package and waits for it, like promote-image: the run name ends with the request id.
prune_package() {
  local package="$1" keep="$2" rid wf started deadline run=""
  rid="prune-$(date -u +%Y%m%d%H%M%S)-${package}"
  dispatch_token || { echo "error: the broker refused a dispatch token" >&2; return 1; }
  wf="${api}/repos/${PROMOTER_REPO}/actions/workflows/${PRUNE_WORKFLOW}"
  started="$(date -u -d "@$(( $(date +%s) - 60 ))" +%Y-%m-%dT%H:%M:%SZ)"
  gh_ -X POST "${wf}/dispatches" -d "$(jq -n --arg ref "${PROMOTER_REF}" --arg p "${package}" --arg k "${keep}" \
      --arg n "${KEEP_NEWEST}" --arg a "${MIN_AGE_DAYS}" --arg m "${MAX_DELETES}" --arg d "${DRY_RUN}" --arg r "${rid}" \
      '{ref: $ref, inputs: {package: $p, keep: $k, "keep-newest": $n, "min-age-days": $a, "max-deletes": $m,
                            "dry-run": $d, "request-id": $r}}')" >/dev/null \
    || { echo "error: could not start ${PROMOTER_REPO} ${PRUNE_WORKFLOW} for ${package}" >&2; return 1; }
  deadline=$((SECONDS + RUN_TIMEOUT_MINUTES * 60))
  while (( SECONDS < deadline )); do
    run="$(gh_ "${wf}/runs?event=workflow_dispatch&created=>=${started}&per_page=50" 2>/dev/null \
      | jq -c --arg rid "${rid}" '[.workflow_runs[]? | select(.display_title | endswith(" " + $rid))][0] // empty')"
    [[ -n "${run}" && "$(jq -r .status <<<"${run}")" == completed ]] && break
    sleep "${PRUNE_POLL_SECONDS:-15}"
  done
  [[ -n "${run}" ]] || { echo "error: the prune run for ${package} (${rid}) never appeared" >&2; return 1; }
  echo "${package}: $(jq -r '.conclusion // .status' <<<"${run}") $(jq -r .html_url <<<"${run}")"
  [[ "$(jq -r .conclusion <<<"${run}")" == success ]]
}
flight_prune_main() {
  local packages p keep rc=0
  packages="$(flight_packages)" || exit 1
  [[ -n "${packages}" ]] || { echo "no packages in ${FLIGHT_HOST}/${FLIGHT_NAMESPACE}"; exit 0; }
  echo "Flight retention, dry-run=${DRY_RUN}: keep the ${KEEP_NEWEST} newest, anything under ${MIN_AGE_DAYS} days, and every tag or digest named below"
  for p in ${packages}; do
    if ! release_pr_token "${GITOPS_OWNER}" "gitops-${p}" 2>/dev/null || ! keep="$(keep_list "${GITOPS_OWNER}/gitops-${p}" "${FLIGHT_HOST}/${FLIGHT_NAMESPACE}/${p}")"; then
      echo "${p}: skipped, ${GITOPS_OWNER}/gitops-${p} cannot be read (no gitops repo: nothing is known, so nothing is deleted)"
      continue
    fi
    keep="$(sort -u <<<"${keep}" | grep -v '^$' | tr '\n' ' ' | sed 's/ $//')"
    if [[ -z "${keep}" ]]; then
      echo "${p}: skipped, its gitops repo names no image (nothing is known, so nothing is deleted)"
      continue
    fi
    echo "${p}: keep ${keep}"
    prune_package "${p}" "${keep}" || rc=1
  done
  exit "${rc}"
}
{{- end -}}

{{- /*
glidepath-catalog.releaseSourceLib: files/lib/release-source.sh (release_source_resolve), as text for a step's environment
(not its script: see the RELEASE_SOURCE_LIB comment in tasks/clearance-gate.yaml). clearance-gate's fetch step evals it to find who wrote what a release PR releases (docs/admin/clearance-gate.md,
"Who proposed a release").
*/ -}}
{{- define "glidepath-catalog.releaseSourceLib" -}}
{{- $s := .Files.Get "files/lib/release-source.sh" -}}
{{- if .Values.agentGates.clearanceCAConfigMap -}}
{{- /* agentGates.clearanceCAConfigMap: the one curl call in the lib that reaches Clearance (POST /v1/provenance) trusts the named CA; the GitHub calls keep the system roots. */ -}}
{{- $s = replace "curl --silent --show-error --max-time 20 --retry 2 --retry-connrefused -w" (printf "curl --cacert %s --silent --show-error --max-time 20 --retry 2 --retry-connrefused -w" (include "glidepath-catalog.clearanceCAFile" . | quote)) $s -}}
{{- end -}}
{{ $s }}
{{- end -}}

{{- /*
agentGates.clearanceCAConfigMap (SEC-10): the ConfigMap (in the run's namespace) whose key `agentGates.clearanceCAKey` holds the CA
that signed Clearance's certificate. A step that calls agentGates.clearanceUrl mounts it at /var/run/clearance-ca and passes the file to
its Clearance curl calls with --cacert; calls to other hosts keep the system roots. Unset: nothing is rendered.
*/ -}}
{{- define "glidepath-catalog.clearanceCAKey" -}}
{{- .Values.agentGates.clearanceCAKey | default "ca.crt" -}}
{{- end -}}
{{- define "glidepath-catalog.clearanceCAFile" -}}
{{- printf "/var/run/clearance-ca/%s" (include "glidepath-catalog.clearanceCAKey" .) -}}
{{- end -}}

{{- /*
glidepath-catalog.protectionLib: files/lib/protection.sh, as text for a step's environment (like releaseSourceLib). clearance-gate's
fetch step evals it to decide which environments to register, and its register step evals it to compare cicd.yaml's production flag
with Clearance's answer (docs/admin/clearance-gate.md, "Which environments are protected").
*/ -}}
{{- define "glidepath-catalog.protectionLib" -}}
{{ .Files.Get "files/lib/protection.sh" }}
{{- end -}}

{{- /*
glidepath-catalog.releaseBaseLib: files/lib/release-base.sh, the base side of the clearance gate's render from the app's own release
record (W-25). The fetch step evals it from its environment (RELEASE_BASE_LIB), so it does not count against the script-size cap.
*/ -}}
{{- define "glidepath-catalog.releaseBaseLib" -}}
{{ .Files.Get "files/lib/release-base.sh" }}
{{- end -}}

{{- /*
glidepath-catalog.policyEvalLib: files/lib/policy-eval.sh (policy_bundle_fetch, policy_eval_env, kyverno_engine,
policy_bundle_ref), to splice into a step script. glidepath-catalog.policyEvalPrepare: files/lib/policy-eval-prepare.py,
to splice between `python3 - <<'PY'` and `PY`. The policy-validation-gate and clearance-gate Tasks both use them, so
the admission verdict Clearance records (C-8) is reached exactly as the policy-validation check reaches its own.
*/ -}}
{{- define "glidepath-catalog.policyEvalLib" -}}
{{ .Files.Get "files/lib/policy-eval.sh" }}
{{- end -}}

{{- define "glidepath-catalog.policyEvalPrepare" -}}
{{ .Files.Get "files/lib/policy-eval-prepare.py" }}
{{- end -}}

{{- /*
glidepath-catalog.chartSafety: bash for the render-manifests Task, which runs `helm template` on a chart and value files the repository can
choose. Helm follows symlinks (.Files.Get, {{ fail ... }} can print a file), so a symlink that leaves the chart directory, or a
symlinked value file, is refused before helm runs. That Task holds no credential at all (docs/admin/security.md); the check stays
because the render's output is read by a credentialed gate and a chart must not be able to put any file of the workspace into it.
*/ -}}
{{- define "glidepath-catalog.chartSafety" -}}
# BEGIN chart-safety
chart_safe() {
  local dir="$1"; shift
  local real f l t
  # not a directory (a chart packaged as an archive, or missing): nothing to scan; helm reports it
  real="$(cd -P -- "${dir}" 2>/dev/null && pwd -P)" || return 0
  while IFS= read -r l; do
    t="$(readlink -f -- "${l}" 2>/dev/null)" || t=""
    case "${t}" in
      "${real}"/*) ;;
      *) echo "the chart contains a symlink that leaves the chart directory (${l#"${dir}"/})"; return 1;;
    esac
  done < <(find "${dir}" -type l)
  for f in "$@"; do
    [[ "${f}" == -* ]] && continue
    [[ -L "${f}" ]] && { echo "a values file is a symlink (${f##*/})"; return 1; }
  done
  return 0
}
# END chart-safety
{{- end -}}

{{- /*
glidepath-catalog.validatorImage: the values gate's validator image (the Task param validator-image of validate-values, policy-validation-gate,
clearance-gate and render-manifests). It carries the cluster's default chart under /opt/airframe/charts, and the gates render with that baked
chart only an environment whose chart is the cluster default at defaultChart.targetRevision (DEFAULT_CHART_REVISION in their fetch steps): any
other revision is an own chart, fetched and rendered like any other. So the image must bake exactly defaultChart.targetRevision, and that value
is the one source of truth for both. Without valuesValidatorImage the image is <valuesValidatorRepository>:<defaultChart.targetRevision>
(Airframe's airframe-validate-image publishes one per release tag, carrying that tag's chart). An override image's tag says nothing about
the chart inside it, so its baked revision must be declared (valuesValidatorChartRevision) and equal defaultChart.targetRevision, or the
render fails: an unknown or different baked chart would be rendered as the default one.
*/ -}}
{{- define "glidepath-catalog.validatorImage" -}}
{{- $rev := toString (required "defaultChart.targetRevision must be set" .Values.defaultChart.targetRevision) -}}
{{- if .Values.valuesValidatorImage -}}
{{- $baked := toString (required "valuesValidatorChartRevision must be set with valuesValidatorImage: the default chart revision baked into that image (it must equal defaultChart.targetRevision)" .Values.valuesValidatorChartRevision) -}}
{{- if ne $baked $rev -}}
{{- fail (printf "valuesValidatorChartRevision (%s) is not defaultChart.targetRevision (%s): valuesValidatorImage must carry the cluster's default chart at its pinned revision" $baked $rev) -}}
{{- end -}}
{{- .Values.valuesValidatorImage -}}
{{- else -}}
{{- printf "%s:%s" (required "valuesValidatorRepository (or valuesValidatorImage) must be set" .Values.valuesValidatorRepository) $rev -}}
{{- end -}}
{{- end -}}

{{- /*
glidepath-catalog.inputGuards: bash for a credentialed step that takes names and a chart source from the repository (a directory name in the
gitops repository, a chart repoURL in cicd.yaml). valid_name: the platform's own name rule, checked BEFORE a name is used anywhere (a path
component is otherwise any string without a slash). valid_chart_source: a chart is fetched only from a host the platform names
(chartSources, plus the default chart's own host), over https (git) or oci://, with a revision, path and chart name of plain characters; the
fetch carries credentials, so it must not be able to go anywhere else. Fixed messages only: nothing from the repository is printed.
*/ -}}
{{- define "glidepath-catalog.inputGuards" -}}
# BEGIN input-guards
valid_name() { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; }
ALLOWED_GIT_HOSTS={{ join " " (concat ((.Values.chartSources | default dict).gitHosts | default (list "github.com")) (ternary (list (regexReplaceAll "^https://([^/]+)/.*$" .Values.defaultChart.repoURL "${1}")) (list) (hasPrefix "https://" (.Values.defaultChart.repoURL | default ""))) ) | quote }}
ALLOWED_OCI_HOSTS={{ join " " (concat ((.Values.chartSources | default dict).ociHosts | default (list "ghcr.io")) (ternary (list (regexReplaceAll "^oci://([^/]+)/?.*$" .Values.defaultChart.repoURL "${1}")) (list) (hasPrefix "oci://" (.Values.defaultChart.repoURL | default ""))) ) | quote }}
valid_chart_source() { # <repoURL> <targetRevision> <path> <chart>
  local url="$1" rev="$2" path="$3" chart="$4" host
  [[ "${rev}" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$ && "${rev}" != *..* ]] || return 1
  [[ "${path}" =~ ^[A-Za-z0-9._/-]{0,200}$ && "${path}" != /* && "${path}" != *..* ]] || return 1
  if [[ "${url}" == oci://* ]]; then
    [[ "${url}" =~ ^oci://([a-z0-9.-]+(:[0-9]+)?)(/[A-Za-z0-9._-]+)*$ ]] || return 1
    host="${BASH_REMATCH[1]}"
    [[ "${chart}" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$ && "${chart}" != *..* ]] || return 1
    [[ " ${ALLOWED_OCI_HOSTS} " == *" ${host} "* ]]
  else
    [[ "${url}" =~ ^https://([a-z0-9.-]+)/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
    host="${BASH_REMATCH[1]}"
    [[ " ${ALLOWED_GIT_HOSTS} " == *" ${host} "* ]]
  fi
}
# env_entry <cluster> <env>: "cluster|env" for a path of the environment shape (<cluster>/<env>/values.yaml). A first directory that is not a plain
# name is not an environment tree at all (docs/, Docs/, a dotted directory): return 3, the path is ignored as it always was. A cluster that is a
# name with an environment that is not has the shape and an invalid name: return 1, the run is refused.
env_entry() {
  valid_name "$1" || return 3
  valid_name "$2" || return 1
  echo "$1|$2"
}
# chart_specs_ok: reads cicd.yaml as JSON; every chart spec in it (deploy.chart and each environment's chart) must be a mapping. A spec the resolver cannot
# read (`chart: "str"`) would otherwise leave the resolved chart empty, and the gate would render the default chart while Argo CD applies another.
chart_specs_ok() {
  jq -e '(.deploy // {}) as $d | ($d | type) == "object" and (($d.environments // []) | type) == "array"
         and ([($d.chart // {})] + [($d.environments // [])[] | (.chart // {})] | all(type == "object"))' >/dev/null 2>&1
}
# every environment of a changed-files plan (<cluster>|<env> lines) has plain names; otherwise the run is refused before any is used
valid_env_plan() { # <file>
  local c e
  while IFS='|' read -r c e; do
    [[ -z "${c}${e}" ]] && continue
    valid_name "${c}" && valid_name "${e}" || return 1
  done < "$1"
}
# END input-guards
{{- end -}}

{{- /*
glidepath-catalog.gitAuth: git_auth <token>, git_auth_clear. A token never goes into a URL or an argument (a failing git command's arguments end up in a log, and
`comment-pr-check-result` posts log excerpts into the PR): it goes in the environment as an HTTP header git sends only to GIT_HOST (the platform's
configured git host, catalog value gitHost), with redirects off so nothing can carry it elsewhere, and no credential helper or prompt.
*/ -}}
{{- define "glidepath-catalog.gitAuth" -}}
# BEGIN git-auth
GIT_HOST={{ (.Values.gitHost | default "github.com") | quote }}
git_auth() { # <token>
  export GIT_CONFIG_COUNT=3 GIT_TERMINAL_PROMPT=0
  export GIT_CONFIG_KEY_0="http.https://${GIT_HOST}/.extraheader" GIT_CONFIG_VALUE_0="Authorization: Basic $(printf 'x-access-token:%s' "$1" | base64 | tr -d '\n')"
  export GIT_CONFIG_KEY_1="http.followRedirects" GIT_CONFIG_VALUE_1="false"
  export GIT_CONFIG_KEY_2="credential.helper" GIT_CONFIG_VALUE_2=""
}
git_auth_clear() { unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1 GIT_CONFIG_KEY_2 GIT_CONFIG_VALUE_2; }
# END git-auth
{{- end -}}

{{- /*
glidepath-catalog.redactSecrets: redact_secrets, a filter for text that is about to be posted where people read it (a PR comment): URL userinfo,
GitHub token shapes, bearer/basic credentials, JWTs and Authorization lines.
*/ -}}
{{- define "glidepath-catalog.redactSecrets" -}}
# BEGIN redact-secrets
redact_secrets() {
  sed -E \
    -e 's#(https?://)[^/@[:space:]]+@#\1[redacted]@#g' \
    -e 's#x-access-token:[^@[:space:]]*#x-access-token:[redacted]#g' \
    -e 's#gh[pousr]_[A-Za-z0-9]{16,}#[redacted]#g' \
    -e 's#github_pat_[A-Za-z0-9_]{16,}#[redacted]#g' \
    -e 's#eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}(\.[A-Za-z0-9_-]*)?#[redacted]#g' \
    -e 's#([Bb]earer|[Bb]asic|[Tt]oken)[[:space:]]+[A-Za-z0-9._~+/=-]{12,}#\1 [redacted]#g' \
    -e 's#([Aa]uthorization:?)[[:space:]]*.*#\1 [redacted]#g'
}
# END redact-secrets
{{- end -}}

{{- /*
glidepath-catalog.ingestLimits: the environment entries (to indent under a step's `env:`) that give a gate's ingest step the limits the render task
renders under (renderManifests), so raising maxFileMiB or maxEnvironments is honoured by both ends.
*/ -}}
{{- define "glidepath-catalog.ingestLimits" -}}
{{- $mib := int ((.Values.renderManifests | default dict).maxFileMiB | default 32) -}}
- name: RENDER_MAX_FILE_BYTES
  value: {{ mul $mib 1048576 | quote }}
- name: RENDER_MAX_TOTAL_BYTES
  value: {{ max 134217728 (mul $mib 4194304) | quote }}
- name: RENDER_MAX_ENVIRONMENTS
  value: {{ (.Values.renderManifests | default dict).maxEnvironments | default 50 | quote }}
{{- end -}}

{{- /*
glidepath-catalog.renderedIngest: files/lib/rendered-ingest.py, to splice between `python3 - <<'PY'` and `PY` in the `ingest` step of
policy-validation-gate and clearance-gate: reads the render-manifests Task's output as data (bounded YAML parse, no tags, file digests
recomputed, no symlink followed) and writes /work/eval/<id>/ from the bytes it read.
*/ -}}
{{- define "glidepath-catalog.renderedIngest" -}}
{{ .Files.Get "files/lib/rendered-ingest.py" }}
{{- end -}}

{{- /*
glidepath-catalog.gatePublish: the `publish` step of a gate's fetch phase. The fetch step's /work holds the PR's checkout, the charts,
the plan and the trusted facts; this copies them onto the run's workspace in three places: inputs/ (what the render task may read:
the checkouts, the charts, the plan, the observability facts), trusted/ (what only the gate reads afterwards: everything else, plus a
PUBLISHED marker naming this run) and rendered/ (empty; the render task writes it). It first empties the volume: a retry, or a volume
cloned from another run, leaves nothing behind. Copies keep symlinks as symlinks and never follow one.
*/ -}}
{{- define "glidepath-catalog.gatePublish" -}}
#!/usr/bin/env bash
set -euo pipefail
[[ "${PHASE}" == fetch ]] || exit 0
# CG-3: a gate that does not apply to this change publishes nothing (its render and decide tasks are skipped).
[[ "${GATE_APPLICABILITY:-run}" != "n/a" ]] || { echo "not applicable to this change: nothing to publish"; exit 0; }
find /publish -mindepth 1 -delete
mkdir -p /publish/inputs /publish/trusted /publish/rendered
shopt -s dotglob nullglob
for p in /work/*; do
  n="${p##*/}"
  case "${n}" in
    repo|base|charts|observability) cp -a "${p}" /publish/inputs/ ;;
  esac
  case "${n}" in
    repo|base|charts) ;;
    *) cp -a "${p}" /publish/trusted/ ;;
  esac
done
[[ -e /work/plan.txt ]] && cp -a /work/plan.txt /publish/inputs/plan.txt
# the plan's shape, when the fetch wrote one (the render task treats its absence as version 1 and refuses a version it does not know)
[[ -e /work/plan.version ]] && cp -a /work/plan.version /publish/inputs/plan.version
find /publish/inputs -name .git -prune -exec rm -rf {} +
# the marker the decide phase requires: the data below was published by this run's own fetch
printf '%s\n' "${PIPELINE_RUN}" > /publish/trusted/PUBLISHED
# and the same marker where the render task reads: it renders nothing a fetch of this run did not publish (a fetch that failed leaves none)
printf '%s\n' "${PIPELINE_RUN}" > /publish/inputs/PUBLISHED
chmod -R a+rX /publish/inputs /publish/trusted
chmod 0777 /publish/rendered
echo "published for the render: $(find /publish/inputs -type f | wc -l) files; trusted: $(find /publish/trusted -type f | wc -l) files"
{{- end -}}

{{- /*
glidepath-catalog.refProtectionMode: refProtection.mode, required (default) or off, nothing else.
*/ -}}
{{- define "glidepath-catalog.refProtectionMode" -}}
{{- $m := (.Values.refProtection | default dict).mode | default "required" -}}
{{- if not (has $m (list "required" "off")) }}{{ fail (printf "refProtection.mode must be required or off, not %q" $m) }}{{ end -}}
{{ $m }}
{{- end -}}

{{- /*
glidepath-catalog.ociLayoutLib: files/lib/oci-layout.sh (oci_layout_validate), to splice into the push-image step. Structural validation of
the OCI layout the build pod wrote: the registry push credential is only used after it passes (docs/admin/security.md).
*/ -}}
{{- define "glidepath-catalog.ociLayoutLib" -}}
{{ .Files.Get "files/lib/oci-layout.sh" }}
{{- end -}}

{{- /*
glidepath-catalog.buildPullSecretName: the name of the read-only pull credential the build pod may mount. Never the push credential.
*/ -}}
{{- define "glidepath-catalog.buildPullSecretName" -}}
{{- $n := (.Values.buildPullCredential | default dict).secretName | default "build-pull-credentials" -}}
{{- if eq $n "registry-credentials" -}}
{{- fail "buildPullCredential.secretName cannot be registry-credentials: the build pod runs the repository's code and must never mount the push credential (docs/admin/security.md)" -}}
{{- end -}}
{{- $n -}}
{{- end -}}

{{- /*
glidepath-catalog.onboardingTaskNames: a bash function, task_names, for a step's script. It is a sed filter that fills in the task
names of the onboarding templates' taskRunSpecs (charts/glidepath-app/files/onboarding-templates), pipeline trust T4 step 3.
Tekton refuses a run whose taskRunSpecs names a task its Pipeline lacks, and three Pipelines differ by what this catalog renders:
  clearance-gate-check  register, or register-advisory and render-check, by the gate's `required`   <CLEARANCE_REGISTER_TASK>, <IF_CLEARANCE_ADVISORY>
  itsm-check            verify-change or verify-change-advisory with a change-management provider, else only the stub's `check`  <ITSM_GATE_TASK>, <IF_ITSM>
  bypass-merge-check    itsm-implement only with a change-management provider                          <IF_ITSM>
A line that ends in `# <IF_...>` is kept (without the marker) when the catalog has that task, and dropped when it does not.
Same decisions as the Pipelines themselves (gateRequired, itsmEnabled), so the two cannot drift; a chart test compares them.
*/ -}}
{{- define "glidepath-catalog.onboardingTaskNames" -}}
{{- $clearanceRequired := eq (include "glidepath-catalog.gateRequired" (dict "root" . "gate" "clearance-gate")) "true" -}}
{{- $itsmOn := eq (include "glidepath-catalog.itsmEnabled" .) "true" -}}
{{- $itsmRequired := eq (include "glidepath-catalog.gateRequired" (dict "root" . "gate" "itsm")) "true" -}}
task_names() {
  sed \
    -e 's#<CLEARANCE_REGISTER_TASK>#{{ ternary "register" "register-advisory" $clearanceRequired }}#g' \
    -e 's#<ITSM_GATE_TASK>#{{ ternary "verify-change" "verify-change-advisory" $itsmRequired }}#g' \
{{- if $clearanceRequired }}
    -e '/<IF_CLEARANCE_ADVISORY>/d' \
{{- else }}
    -e 's# *\# <IF_CLEARANCE_ADVISORY>$##' \
{{- end }}
{{- if $itsmOn }}
    -e 's# *\# <IF_ITSM>$##'
{{- else }}
    -e '/<IF_ITSM>/d'
{{- end }}
}
{{- end -}}

{{/*
Who writes the gate ledger (comment-pr-check-result's promotion-ready step; pipeline trust T4, W-8): direct (the task patches the
release record as its own account) or api (glidepath-api's gate-verdict route writes it as glidepath-api).
*/}}
{{- define "glidepath-catalog.gateLedgerWriter" -}}
{{- $w := ((.Values.promotion.gateLedger | default dict).writer | default "api") -}}
{{- if not (has $w (list "direct" "api")) -}}{{- fail (printf "promotion.gateLedger.writer must be direct or api, not %q" $w) -}}{{- end -}}
{{- $w -}}
{{- end -}}

{{/*
How api-compat-gate and policy-validation-gate hand their full report to comment-pr-check-result (pipeline trust T4, W-8; hangar
specs/plans/pipeline-trust-t4-split-runner.md, "Addendum: the last runner gate reports"): configmap (the gate writes gate-report-<run>
as its own account, pipeline-runner) or log (the gate prints the report into its own step log and comment-pr reads it from that pod:
nothing writes a ConfigMap).
*/}}
{{- define "glidepath-catalog.gateReportTransport" -}}
{{- $t := ((.Values.gateReports | default dict).transport | default "log") -}}
{{- if not (has $t (list "configmap" "log")) -}}{{- fail (printf "gateReports.transport must be configmap or log, not %q" $t) -}}{{- end -}}
{{- $t -}}
{{- end -}}

{{- /*
glidepath-catalog.gateReportEmit: gate_report_emit, for a gate step with gateReports.transport log. The report file is printed into the step's
own log as `glidepath:gate-report <gate> <sha256> <i> <n> <chunk>` lines: gzip, then base64, cut into chunks under the container runtime's
16 KiB line split. The digest also goes to the step's report-digest result, which only the step's script can write: the reader
(gateReportReadLog) takes only the set with that digest, so lines that app-controlled text printed into the log (an oasdiff change, a Kyverno
message), before or instead of these, are never taken. The caller still prints the set last.
*/ -}}
{{- define "glidepath-catalog.gateReportEmit" -}}
gate_report_emit() { # <gate> <report file> <report-digest result path>
  local b64 sum n i
  b64="$(gzip -c < "$2" | base64 | tr -d '\n')"
  sum="$(printf '%s' "${b64}" | sha256sum | cut -d' ' -f1)"
  n=$(( (${#b64} + 5999) / 6000 ))
  for (( i = 0; i < n; i++ )); do
    printf 'glidepath:gate-report %s %s %d %d %s\n' "$1" "${sum}" "$(( i + 1 ))" "${n}" "${b64:$(( i * 6000 )):6000}"
  done
  printf '%s' "${sum}" > "$3"
}
{{- end -}}

{{- /*
glidepath-catalog.gateReportReadLog: for comment-pr-check-result with gateReports.transport log. gate_report_source names the Task and step
whose log holds a gate's report (nothing for a gate whose report is still a ConfigMap, clearance-gate). gate_report_from_log reads it from the
TaskRuns of THIS PipelineRun that run that Task (taskrun_results: the controller sets those labels, and no task account can create a TaskRun)
and carry a report-digest result, container step-<step> only, takes only the set with that digest (the step's script wrote it; text in the log
cannot), and prints the newest such report, or nothing (the comment then falls back to the summary). Needs taskrun_results, NAMESPACE, kubectl.
*/ -}}
{{- define "glidepath-catalog.gateReportReadLog" -}}
gate_report_source() { # <gate>: "<task> <step>", or nothing
  case "$1" in
    api-compat) echo "api-compat-gate check" ;;
    policy-validation) echo "policy-validation-gate evaluate" ;;
  esac
}
gate_report_from_log() { # <gate> <task> <step>: the report, or nothing
  local runs pod sum b64 out=""
  runs="$(jq -r --arg t "$2" '[.items[]? | select(.metadata.labels["tekton.dev/task"] == $t and (.status.podName // "") != "")
      | {pod: .status.podName, ts: (.metadata.creationTimestamp // ""),
         sum: ([.status.results[]? | select(.name == "report-digest") | .value][0] // "")}
      | select(.sum | test("^[0-9a-f]{64}$"))]
    | sort_by(.ts) | .[] | "\(.pod) \(.sum)"' <<<"${taskrun_results:-}" 2>/dev/null || true)"
  while read -r pod sum; do
    [[ -n "${pod}" ]] || continue
    b64="$(kubectl logs "${pod}" -n "${NAMESPACE}" -c "step-$3" 2>/dev/null \
      | redact_secrets \
      | grep -E "^glidepath:gate-report $1 ${sum} [0-9]+ [0-9]+ [A-Za-z0-9+/=]+\$" \
      | awk '!($4 in c) { c[$4] = $6; n = $5 + 0 }
        END { if (n < 1) exit 1; for (i = 1; i <= n; i++) { if (!(i in c)) exit 1; printf "%s", c[i] } }')" || continue
    [[ "$(printf '%s' "${b64}" | sha256sum | cut -d' ' -f1)" == "${sum}" ]] || continue
    out="$(base64 -d <<<"${b64}" 2>/dev/null | gzip -dc 2>/dev/null || true)"
  done <<<"${runs}"
  [[ -z "${out}" ]] || printf '%s\n' "${out}"
}
{{- end -}}

{{- /*
CG-3: the classify step a gate's first Task runs first (stepactions/classify-change.yaml), with the host Task's params and
results for it. A host Task declares classifyParams under params, classifyResults under results, and classifyStep first under
steps; every later step of the fetch side reads `$(steps.classify.results.applicability)` and does nothing on "n/a". The host
Task's own params repo-url, revision and pr-number and the volume github-token-broker-token feed the step. classify-gate ""
(the default, every other use of the Task) asks nothing and answers run.
*/ -}}
{{- define "glidepath-catalog.classifyParams" -}}
- name: classify-gate
  type: string
  default: ""
  description: "CG-3: the gate whose first task this is (its releaseGuardrails name); the classify step then asks glidepath-api for the PR head's change kind. Empty: nothing is asked, the step answers run."
- name: classify-refuse-multiple-images
  type: string
  default: "false"
  description: '"true" (the content gates): where the gate runs, refuse a PR head that brings more than one distinct new image (spec Q8).'
{{- end -}}
{{- define "glidepath-catalog.classifyResults" -}}
- name: change-kind
  description: "CG-3: the PR head's change kind (image-release, rollback, config, no-op); empty when no gate was named."
  value: $(steps.classify.results.change-kind)
- name: applicability
  description: "CG-3: run | advisory | n/a for this gate - the gate Pipeline's `when`s read it."
  value: $(steps.classify.results.applicability)
- name: judged-kind
  description: "CG-5: the kind the gates judged (an unknown kind, an unavailable classification and a change whose images only a render can show are image-release); a gate's config variant runs only for config."
  value: $(steps.classify.results.judged-kind)
- name: change-reason
  description: "CG-3: why, in one line."
  value: $(steps.classify.results.change-reason)
- name: gate-table
  description: "CG-3: every Glidepath gate's answer for this head, for the shared Change classification comment."
  value: $(steps.classify.results.gate-table)
- name: classification-source
  description: "CG-3: api, fallback (glidepath-api did not answer: judged as an image release) or none."
  value: $(steps.classify.results.classification-source)
- name: classification-reason
  description: "CG-3: the classification's own reason, the same for every gate of this head."
  value: $(steps.classify.results.classification-reason)
{{- end -}}
{{- define "glidepath-catalog.classifyStep" -}}
- name: classify
  ref:
    resolver: cluster
    params:
      - { name: kind, value: stepaction }
      - { name: name, value: classify-change }
      - { name: namespace, value: {{ .Release.Namespace }} }
  imagePullPolicy: IfNotPresent
  params:
    - { name: gate, value: $(params.classify-gate) }
    - { name: repo-url, value: $(params.repo-url) }
    - { name: revision, value: $(params.revision) }
    - { name: pr-number, value: $(params.pr-number) }
    - { name: namespace, value: $(context.taskRun.namespace) }
    - { name: token-volume, value: github-token-broker-token }
    - { name: refuse-multiple-images, value: $(params.classify-refuse-multiple-images) }
{{- end -}}
{{- /* The first line of a later step's script on the fetch side: nothing to do when the gate is n/a (env GATE_APPLICABILITY). */ -}}
{{- define "glidepath-catalog.notApplicableExit" -}}
[[ "${GATE_APPLICABILITY:-run}" != "n/a" ]] || { echo "not applicable to this change (the classify step says why): nothing to do"; exit 0; }
{{- end -}}
{{- define "glidepath-catalog.applicabilityEnv" -}}
- name: GATE_APPLICABILITY
  value: $(steps.classify.results.applicability)
{{- end -}}
{{- /*
glidepath-catalog.notApplicableTask (CG-3, spec section 6.2 Q2 (a)): a gate Pipeline's `not-applicable` task, run only when the
classify result of task .from is n/a; every other task of the gate is skipped then. Usage:
{{ include "glidepath-catalog.notApplicableTask" (dict "root" . "gate" "sast" "from" "extract-promoted-image") }}
*/ -}}
{{- define "glidepath-catalog.notApplicableTask" -}}
- name: not-applicable
  when:
    - { input: $(tasks.{{ .from }}.results.applicability), operator: in, values: ["n/a"] }
  runAfter: [{{ .from }}]
  taskRef:
    resolver: cluster
    params:
      - { name: kind, value: task }
      - { name: name, value: gate-not-applicable }
      - { name: namespace, value: {{ .root.Release.Namespace }} }
  params:
    - { name: gate, value: {{ .gate }} }
    - { name: change-kind, value: $(tasks.{{ .from }}.results.change-kind) }
    - { name: reason, value: $(tasks.{{ .from }}.results.change-reason) }
{{- end -}}
{{- /*
glidepath-catalog.singlePathPlan (CG-3): glidepath-catalog.gatePlan for a gate whose Pipeline has one path for its check
(values, policy-validation, clearance-gate, itsm, provenance): run or advisory is fixed when the Pipeline is rendered, so a matrix
row that runs for some kinds and advises for others cannot be rendered and fails here. The content gates have both copies.
*/ -}}
{{- define "glidepath-catalog.singlePathPlan" -}}
{{- $p := include "glidepath-catalog.gatePlan" . | fromJson -}}
{{- if and $p.run $p.advisory -}}
{{- fail (printf "releaseGuardrails: %s's row runs for some change kinds and advises for others; its Pipeline has one path for its check - make the gate required: false (advisory everywhere) or keep its kinds run|n/a (docs/admin/release-guardrails.md, \"Change kinds\")" .gate) -}}
{{- end -}}
{{- /* The Pipeline (and the onboarding templates' task names) pick the hard or advisory path from `required`, so a required
gate's row must never advise, and a gate that is not required never runs (required: false makes every run advisory). */ -}}
{{- if and $p.required $p.advisory -}}
{{- fail (printf "releaseGuardrails: %s is required but its kinds row advises; its Pipeline picks the hard or advisory path from required - set required: false instead of advisory kinds (docs/admin/release-guardrails.md, \"Change kinds\")" .gate) -}}
{{- end -}}
{{- $p | toJson -}}
{{- end -}}

{{- /*
glidepath-catalog.signingPolicyShell (CG-5, docs/admin/commit-signing.md "A config change"): the shell function load_signing_policy, the
release-signing policy of one app as verify-commit-signature reads it, for the two Tasks that judge a gitops PR itself
(verify-gitops-change, verify-gitops-merge). Needs `fail` (a function that exits non-zero), kubectl, jq, and the env APP_NAME,
APP_NAMESPACE (the app's -cicd namespace) and CATALOG_NAMESPACE. It sets
  allowed_emails    the gitsign signers allowed for the app, one per line
  gm_enabled        "true" only when the GitHub-merge path is on for the app
  gm_mode           merger | strict (cicd.yaml can only tighten it, to strict)
  gm_approvals      whole number: the higher of the policy's requiredApprovals and cicd.yaml's
  gm_mergers        allowed GitHub logins, lowercase, one per line
The same merge rules as verify-commit-signature; only what a config change needs is read here.
*/ -}}
{{- define "glidepath-catalog.signingPolicyShell" -}}
load_signing_policy() {
  local policy_doc policy app_config dev_mode dev_approvals
  policy_doc="$(kubectl get configmap release-signing-policy -n "${CATALOG_NAMESPACE}" -o jsonpath='{.data.policy\.json}')" || policy_doc=""
  [[ -n "${policy_doc}" ]] || fail "release-signing-policy in ${CATALOG_NAMESPACE} has no policy.json - the catalog chart renders it; refusing to judge a change without a policy"
  policy="$(jq -c --arg app "${APP_NAME}" '(.defaults // {}) * (.apps[$app] // {})' <<<"${policy_doc}")" || fail "release-signing-policy is not JSON"
  allowed_emails="$(jq -r '(.allowedCommitSigners // [])[] | strings' <<<"${policy}" | sed -E 's/^\s+|\s+$//g' | { grep -v '^$' || true; })"
  gm_enabled="$(jq -r '.githubMerge.enabled // false' <<<"${policy}")"
  gm_mode="$(jq -r '.githubMerge.mode // "merger"' <<<"${policy}")"
  gm_approvals="$(jq -r '.githubMerge.requiredApprovals // 0' <<<"${policy}")"
  gm_mergers="$(jq -r '(.githubMerge.allowedMergers // [])[] | strings | ascii_downcase' <<<"${policy}" | sed -E 's/^\s+|\s+$//g' | { grep -v '^$' || true; })"
  # The app's own cicd.yaml can only TIGHTEN: strict wins over merger, the higher approval count wins.
  app_config="$(kubectl get configmap "${APP_NAME}-policy-config" -n "${APP_NAMESPACE}" -o json 2>/dev/null || echo '{}')"
  dev_mode="$(jq -r '.data["github-merge-mode"] // ""' <<<"${app_config}")"
  dev_approvals="$(jq -r '.data["github-merge-required-approvals"] // "0"' <<<"${app_config}")"
  [[ "${dev_mode}" == "strict" ]] && gm_mode="strict"
  [[ "${dev_approvals}" =~ ^[0-9]+$ ]] || dev_approvals=0
  [[ "${gm_approvals}" =~ ^[0-9]+$ ]] || fail "release-signing policy for ${APP_NAME}: githubMerge.requiredApprovals '${gm_approvals}' is not a whole number"
  (( dev_approvals > gm_approvals )) && gm_approvals="${dev_approvals}"
  [[ "${gm_mode}" == "merger" || "${gm_mode}" == "strict" ]] || fail "release-signing policy for ${APP_NAME}: githubMerge.mode '${gm_mode}' is not merger or strict"
  return 0
}
{{- end -}}

{{- /*
glidepath-catalog.webFlowVerifyShell (CG-5): the shell function web_flow_verify <sha> <label>, the check that a commit is one GitHub's
web-flow key signed as GitHub itself, shared by verify-commit-signature (an app commit's merge) and verify-gitops-merge (a gitops PR's
merge, after it lands) so the pinned keys live in one place. Run inside a git repository that holds <sha>. It calls `fail <message>`
(a function that exits) for a signature that does not verify against the keyring baked into the toolbox image, an unknown or retired
key, or a committer that is not GitHub, and otherwise sets key_id (the last 16 hex of the key's fingerprint). Env: WEB_FLOW_KEYRING
(default /etc/glidepath/github-web-flow.gpg). Tests: tests/verify_commit_signature_test.sh (real recorded commits).
*/ -}}
{{- define "glidepath-catalog.webFlowVerifyShell" -}}
web_flow_verify() { # <sha> <label>
  local sha="$1" label="$2" keyring gpg_wrapper gpg_status status_lines sig_ts primary_fpr key_not_after
  local headers; headers="$(git cat-file commit "${sha}" | sed '/^$/q')"
  # 1. Signature. git splits the commit into signature + signed payload exactly as it
  #    signs it (a hand-rolled split got the trailing newline wrong on GitHub's
  #    newline-less messages - BADSIG on every real one); gpgv checks it against a
  #    keyring that holds only GitHub's web-flow keys, baked into the toolbox image
  #    with a fingerprint assert, never fetched at verify time. git's own exit code
  #    is not used: it reads an expired key's valid signature (EXPKEYSIG) as bad.
  keyring="${WEB_FLOW_KEYRING:-/etc/glidepath/github-web-flow.gpg}"
  [[ -s "${keyring}" ]] || fail "the GitHub web-flow keyring ${keyring} is missing from the toolbox image"
  gpg_wrapper="$(mktemp)"
  cat > "${gpg_wrapper}" <<'WRAP'
#!/usr/bin/env bash
# git calls: <program> --keyid-format=long --status-fd=1 --verify <sigfile> -
sig=""; prev=""
for a in "$@"; do [[ "${prev}" == "--verify" ]] && sig="${a}"; prev="${a}"; done
exec gpgv --status-fd 1 --keyring "${WEB_FLOW_KEYRING_PATH}" "${sig}" -
WRAP
  chmod +x "${gpg_wrapper}"
  gpg_status="$(WEB_FLOW_KEYRING_PATH="${keyring}" git -c gpg.program="${gpg_wrapper}" verify-commit --raw "${sha}" 2>&1 || true)"
  status_lines="$(grep -E '^\[GNUPG:\] ' <<<"${gpg_status}" || true)"
  if grep -qE '^\[GNUPG:\] (BADSIG|ERRSIG|NO_PUBKEY|REVKEYSIG) ' <<<"${status_lines}"; then
    fail "${label}: the OpenPGP signature does not verify against GitHub's web-flow keys ($(grep -oE '^\[GNUPG:\] (BADSIG|ERRSIG|NO_PUBKEY|REVKEYSIG) [0-9A-F]+' <<<"${status_lines}" | head -1 | cut -d' ' -f2-)) - signed by an unknown key, or altered after signing"
  fi
  [[ "$(grep -cE '^\[GNUPG:\] VALIDSIG ' <<<"${status_lines}")" == "1" ]] \
    || fail "${label}: gpgv reported no single valid signature: ${status_lines:-(no status output)}"
  # VALIDSIG <signing fpr> <date> <sig timestamp> <expiry> <ver> <reserved> <pk algo> <hash algo> <class> <primary fpr>
  read -r _ _ _ _ sig_ts _ _ _ _ _ _ primary_fpr <<<"$(grep -E '^\[GNUPG:\] VALIDSIG ' <<<"${status_lines}")"
  # Pinned web-flow keys: the primary fingerprint, and the last signature time it is
  # accepted for (0 = no limit). The 2017 key expired when GitHub rotated on
  # 2024-01-16T20:00:00Z (its own expiry, 1705435200). A new key fails closed with its
  # fingerprint in the message: add it here AND to the toolbox keyring
  # (catalog/toolbox/github-web-flow.asc + the Dockerfile's assert), then rebuild.
  case "${primary_fpr}" in
    968479A1AFF927E37D1A566BB5690EEEBB952194) key_not_after=0 ;;
    5DE3E0509C47EA3CF04A42D34AEE18F83AFDEB23) key_not_after=1705435200 ;;
    *) fail "${label}: signed by unknown GitHub key ${primary_fpr} - GitHub may have rotated its web-flow key; see docs/admin/commit-signing.md (Rotation)" ;;
  esac
  if (( key_not_after > 0 && sig_ts >= key_not_after )); then
    fail "${label}: signed by GitHub's retired web-flow key ${primary_fpr} after it expired (signature time ${sig_ts})"
  fi
  key_id="${primary_fpr: -16}"

  # 2. Committer. GitHub's merge button commits as GitHub itself.
  grep -qE '^committer GitHub <noreply@github\.com> ' <<<"${headers}" \
    || fail "${label}: web-flow-signed but the committer is $(grep -m1 '^committer ' <<<"${headers}" | sed -E 's/^committer (.*) [0-9]+ [-+][0-9]{4}$/\1/'), not GitHub <noreply@github.com>"
}
{{- end -}}

{{- /*
glidepath-catalog.gateOrchestratorGates (orchestrated gates, GO-3): the gates the gate-orchestrator Pipeline runs as child PipelineRuns, as a
JSON array in registry order: { name, pipeline, params (names; app-name and app-namespace are filled from the run's namespace, the others
from the gates- run's params), workspace (the one `gate` volumeClaimTemplate the render-based gates take), accounts ({task: ServiceAccount}),
timeouts }. One entry per registry gate that has a Glidepath check run: no gate posted by another App (`check`), and not image-promotion
(the promote pipeline's). Each child is the gate's existing Pipeline, unchanged, with what the gitops template of the fan-out mode
(charts/glidepath-app/files/onboarding-templates/gitops-repo/pull-request-<gate>.yaml) passes it: tests/gate_orchestrator_test.py compares
params, accounts, workspace and timeouts with those files, so the two cannot drift. A registry gate with no shape here gets no child and no
check run (its required check then holds the PR: fail closed), and the same test fails first.
*/ -}}
{{- define "glidepath-catalog.gateOrchestratorGates" -}}
{{- $root := . -}}
{{- $std := list "repo-url" "revision" "pr-number" -}}
{{- $withApp := list "repo-url" "revision" "app-name" "pr-number" -}}
{{- $t14 := dict "tasks" "14m" "finally" "4m" "pipeline" "18m" -}}
{{- $clearanceRequired := eq (include "glidepath-catalog.gateRequired" (dict "root" . "gate" "clearance-gate")) "true" -}}
{{- $itsmRequired := eq (include "glidepath-catalog.gateRequired" (dict "root" . "gate" "itsm")) "true" -}}
{{- $clearanceAccounts := dict "render" "source-runner" "fetch" "clearance-gate" "join-release" "release-record-writer" -}}
{{- if $clearanceRequired }}{{ $_ := set $clearanceAccounts "register" "clearance-gate" }}{{ else }}{{ $_ := set $clearanceAccounts "register-advisory" "clearance-gate" }}{{ $_ := set $clearanceAccounts "render-check" "clearance-gate" }}{{ end -}}
{{- $itsmAccounts := dict -}}
{{- if eq (include "glidepath-catalog.itsmEnabled" .) "true" }}{{ $_ := set $itsmAccounts (ternary "verify-change" "verify-change-advisory" $itsmRequired) "release-record-writer" }}{{ end -}}
{{- $shapes := dict
  "agent-gates" (dict "params" $std "accounts" (dict "agent-gates" "clearance-gate") "timeouts" (dict "tasks" "11m" "finally" "4m" "pipeline" "15m"))
  "api-compat" (dict "params" $std "timeouts" $t14)
  "clearance-gate" (dict "params" $withApp "workspace" true "accounts" $clearanceAccounts "timeouts" (dict "tasks" "30m" "finally" "4m" "pipeline" "34m"))
  "image-scan" (dict "params" $std "timeouts" (dict "tasks" "19m" "finally" "4m" "pipeline" "23m"))
  "itsm" (dict "params" $std "accounts" $itsmAccounts "timeouts" $t14)
  "policy-validation" (dict "params" $withApp "workspace" true "accounts" (dict "render" "source-runner") "timeouts" $t14)
  "provenance" (dict "params" (list "repo-url" "revision" "pr-number" "app-namespace" "app-name") "timeouts" (dict "tasks" "17m" "finally" "4m" "pipeline" "21m"))
  "qa" (dict "params" $std "timeouts" $t14)
  "sast" (dict "params" $std "timeouts" $t14)
  "sbom" (dict "params" $std "timeouts" $t14)
  "values" (dict "params" $withApp "workspace" true "accounts" (dict "render" "source-runner") "timeouts" (dict "tasks" "12m" "finally" "4m" "pipeline" "16m")) -}}
{{- $out := list -}}
{{- range (include "glidepath-catalog.guardrails" . | fromJsonArray) -}}
{{- if and (not .check) (hasKey $shapes .name) -}}
{{- $s := index $shapes .name -}}
{{- $out = append $out (dict "name" .name "pipeline" (printf "%s-check" .name) "params" $s.params "workspace" (hasKey $s "workspace") "accounts" ($s.accounts | default dict) "timeouts" $s.timeouts) -}}
{{- end -}}
{{- end -}}
{{- $out | toJson -}}
{{- end -}}

{{- /* glidepath-catalog.gateOrchestratorLib: files/lib/gate-orchestrator.sh, spliced into the three gate-orchestrator Tasks' scripts. */ -}}
{{- define "glidepath-catalog.gateOrchestratorLib" -}}
{{ .Files.Get "files/lib/gate-orchestrator.sh" }}
{{- end -}}

{{- /* glidepath-catalog.gateOrchestratorEnv: the env every gate-orchestrator step shares (URLs, token files, the check-run name prefix). */ -}}
{{- define "glidepath-catalog.gateOrchestratorEnv" -}}
- { name: NAMESPACE, value: $(context.taskRun.namespace) }
- { name: PAC_APP_NAME, value: {{ .Values.pipelinesAsCode.applicationName | quote }} }
- { name: PROMOTER_TOKEN_URL, value: http://cdevents-broker-auth.platform-system.svc.cluster.local:8080/promoter-token }
- { name: PROMOTER_TOKEN_FILE, value: /var/run/secrets/promoter/token }
- { name: API_URL, value: {{ .Values.promotion.gateLedger.apiUrl | quote }} }
- { name: ORCH_TOKEN_FILE, value: /var/run/secrets/orchestrator/token }
{{- end -}}

{{- /* glidepath-catalog.gateOrchestratorVolumes / ...Mounts: the projected tokens (audiences glidepath-promoter, glidepath-gate-orchestrator). */ -}}
{{- define "glidepath-catalog.gateOrchestratorPromoterVolume" -}}
- name: promoter-token
  projected:
    sources:
      - serviceAccountToken:
          path: token
          audience: glidepath-promoter
          expirationSeconds: 3600
{{- end -}}
{{- define "glidepath-catalog.gateOrchestratorApiVolume" -}}
- name: orchestrator-token
  projected:
    sources:
      - serviceAccountToken:
          path: token
          audience: glidepath-gate-orchestrator
          expirationSeconds: 3600
{{- end -}}

{{/*
Orchestrated gates (GO-4): which retest command is right for a gate's own advice text. A gate run as a child of a `gates-` run (gates.mode:
orchestrated, charts/glidepath-app) carries the label hangar.io/gates-run (set by gate-orchestrator-run-gates); a fan-out gate run does not. Tekton
copies a PipelineRun's labels to its TaskRuns and their pods, so the downward API hands the label to a step as GATES_RUN: empty in fan-out mode.
In orchestrated mode no per-gate PaC template exists, so `/retest <gate>-` starts nothing; `/retest gates-` is the command, and it re-runs only the
gates that are not already green.
*/}}
{{- define "glidepath-catalog.gatesRunEnv" -}}
- name: GATES_RUN
  valueFrom:
    fieldRef:
      fieldPath: "metadata.labels['hangar.io/gates-run']"
{{- end }}

{{/* RETEST_CG: the command to quote for clearance-gate, in a bash step that has GATES_RUN (above). Fan-out text is unchanged. */}}
{{- define "glidepath-catalog.retestCmdClearanceGate" -}}
RETEST_CG="/retest clearance-gate-"; [[ -z "${GATES_RUN:-}" ]] || RETEST_CG="/retest gates-"
{{- end }}

{{/*
RETEST_GATE and retest_fix for a bash step that has GATES_RUN (glidepath-catalog.gatesRunEnv): the name to put in `/retest <name>-` for this
step's gate (the gate's own in fan-out mode, `gates` in orchestrated mode), and a filter that rewrites any `/retest <gate>-` in a text to
`/retest gates-` (the advice a gate's own log or recommendation carries). In fan-out mode (GATES_RUN empty) the name is GATE_NAME and the filter
is `cat`: the text is exactly what it always was.
*/}}
{{- define "glidepath-catalog.retestGateFn" -}}
RETEST_GATE="${GATE_NAME}"
retest_fix() { cat; }
if [[ -n "${GATES_RUN:-}" ]]; then
  RETEST_GATE=gates
  retest_fix() { sed -E '/^<!-- glidepath:/!s#/retest [a-z][a-z-]*-#/retest gates-#g'; }
fi
{{- end }}
