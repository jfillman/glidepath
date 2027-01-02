# Changelog

Notable changes to Glidepath. Newest first.

## Unreleased

### The Trivy server's cache limit is 4Gi, and configurable

- `trivyServer.cacheSizeLimit` (default `4Gi`, was a fixed 2Gi): the unpacked vulnerability DB has grown to 1.9 GiB. Over the limit
  the kubelet evicts the server, and every scan downloads the DB itself. The server restarts once on upgrade.

### The cicd.yaml scope rules judge every field of a value that changes its type

- `tools/cicd_scope.py`: when a value changes its type (a flow in the list form that becomes a mapping with `steps`, or `null` that
  becomes a list), an agent's change is judged on each field of the old and the new value, not only on the value that holds them.
  Rewriting a flow in the other form stays open, unless a step has a human-only field or `required: false`: then a person makes
  the change. See [contract.md](docs/admin/contract.md).
- A `pipelines` or `deploy` value of the wrong type in the old file no longer stops the scope rules with a traceback.
- A boolean and a number are always different values (`required: 1` and `required: true`); `1` and `1.0` are equal.
- **Security (low):** a field that may only get stricter could be loosened in two steps (`requiredApprovals: 2`, `2.0`, `0`), and a
  person-only field could be set while a flow changed its form. Numbers are now compared by value, and a change from a value that the
  rule can't compare needs a person. An environment listed twice and a test step with `required: null` no longer pass these rules.

### Pipeline namespaces carry `hangar.io/registry-push: "true"`

- Preparation: the `registry-credentials` Secret can later hold a push credential in `-cicd` namespaces and a pull-only one
  everywhere else. Nothing reads the label yet, and every namespace still gets the same Secret.

### Apps can get a registry credential that only pulls

- New value `registryCredentials.pullKey` in `glidepath-control-plane`: pipeline namespaces keep the push credential, all other
  managed namespaces get the key you name. Empty (default) changes nothing. Read the steps before setting it:
  [secrets-management.md](docs/admin/secrets-management.md#a-pull-only-credential-for-apps).

### Rekor's search index survives a replaced pod

- `rekor-redis` gets a persistent volume (1Gi). On the chart's default, an emptyDir, every replaced pod emptied the index, and the
  `provenance`, `sast` and `qa` gates then failed for each image signed before that, although its log entry was still there.
- **After upgrading, rebuild the index once:** the new volume starts empty. Steps:
  [image-signing.md](docs/admin/image-signing.md#rekors-search-index).

### An app without a gitops repository can run `onboarding-resync` again

- `cicd-run-shape` refused the run because such an app's trigger file passes `gitops-repo-url: ""`. It now admits exactly the
  empty value or the app's own `https://github.com/<owner>/gitops-<app-name>`, for that parameter only.

### Offboarding deletes an app's pipeline namespace (OFF-2)

- `glidepath-app` renders the `<type>-<app>-cicd` Namespace, so removing the app deletes it, with its runs, release
  records, caches and Secrets. Before, it stayed, still receiving the shared credentials. What is lost and kept:
  [onboarding-mechanics.md](docs/admin/onboarding-mechanics.md#offboarding-one-application).
- The Namespace is annotated `Prune=false`: only deleting the Application deletes it. `tenant-onboarding` no longer sets
  `CreateNamespace` or `managedNamespaceMetadata`. To undo it, add `Delete=false` to the annotation.
- The `tenant-onboarding` ApplicationSet is annotated `Prune=confirm,Delete=confirm`: Argo CD asks a person before it
  removes it, and every app with it. It does not guard a `kubectl delete` or files removed from the tenants repository.
- The `platform-onboarding` AppProject carries Argo CD's finalizer, so uninstalling the control plane no longer deletes
  it under the Applications that still need it, which left them hanging.
- New `offboarding-kind` workflow: the real chart and ApplicationSet on Argo CD v3.5.0 in kind.

### A check for a tenants repository's identity files (GATE-3)

- New `tools/check_tenant_identity.py` and reusable workflow `tenant-identity.yaml`: a tenants repository fails a pull
  request whose identity files would give the onboarding `ApplicationSet`s a missing or empty field, a folder that
  differs from the file, or two `Application`s of one name. See
  [onboarding mechanics](docs/admin/onboarding-mechanics.md#checking-a-tenants-repository).

### Offboarding deletes an app's AppProjects after its Applications (OFF-1)

- The three AppProjects `glidepath-app` renders carry `resources-finalizer.argocd.argoproj.io`, so Argo CD keeps each
  until no Application names it. Before, `<app>-lower` could go while its environments' Applications still needed it to
  delete their workloads, leaving them stuck. A project can outlast its last Application by up to
  `timeout.reconciliation`.

### Rollout duration on the release record and glidepath-api (RO-5a)

- The relay accepts an optional `status.duration` (Argo Rollouts 1.11) on a fact and carries `startedAt`, `finishedAt`,
  `manualPauseSeconds` and `completionStatus` to the release CDEvents and the release record (`duration*` keys).
  `GET /v1/apps/{app}/releases[/{chainId}]` returns them as `duration`, `null` when no fact reported one, never zero.
  A fact without the field (a 1.9 or 1.10 controller) is accepted as before. See ADR-0021.

### glidepath-api reads people-dex's keys over https with a named CA

- New `OIDC_JWKS_CA_FILE`: a PEM added to the system roots for the OIDC key fetch only. The chart's
  `api.oidc.jwksCAConfigMap` (default empty, so the default render is unchanged) mounts a ConfigMap's `ca.crt`
  read-only and sets it. A plain-http `OIDC_JWKS_URL` now logs a warning at start; it is not refused.

### preflight: the gateway token's default audience is `autopilot`

- `agentPreflight.audience` now defaults to `autopilot`, the audience Autopilot's gateway accepts for in-cluster
  service-account tokens (`AUTOPILOT_RUN_AUDIENCES`, default `autopilot`). The old default, `autopilot-gateway`, was
  refused, so the check could not launch runs once `agentPreflight.gatewayUrl` was set. The docs and value comments
  now name the gateway's current settings (`AUTOPILOT_DELEGATES`, `AUTOPILOT_ADMINS`) instead of the retired
  `CLEARANCE_*` names.

### platform-images-ci no longer loses a change, and an error no longer reads as "unchanged"

- `platform-images-ci.yaml` compares each image's source with the commit of the image pinned now, as `broker-image-ci.yaml` does, not
  with the push's own start. GitHub keeps one waiting run per concurrency group, so a push could lose its run and its change was
  then in no image.
- Both workflows skip an image only when the check says "unchanged" (exit 1). A check that fails now fails the run; before, it skipped
  the image and the run was green. The check is one script, `hack/ci/image-changed.sh`.

### Orchestrated gates: the plan step reads the classify step's gate table

- In orchestrated mode every pull request ran every gate, even a no-op one. The plan step took the gate table through
  `$(steps.classify.results.gate-table)`, and Tekton's entrypoint reads a step result that is a JSON object of strings as
  an object, so the variable became an empty string and the plan fell back to "every gate runs". The step now reads the
  result file the classify step wrote (`/tekton/steps/step-classify/results/gate-table`). Fanout mode is unchanged.

### clearance-gate: the diff starts from the last healthy release (W-25, PR 3)

- The base side of the gate's render now uses the render inputs of the last release that was healthy for the same app, cluster and
  environment (the record with the newest `healthyAt`, whatever its state is now): that release's chart at its recorded commit, with the
  values it was injected with. A chart change made outside the pull request therefore appears in the diff. Records that never were
  healthy are not used.
- Without a usable record the base is Git, as before. The gate does not fail for it, and the pull request comment says which base was used and why.
- An environment uses the new base after its first healthy release on a catalog that writes the inputs (PR 2).

### cicd.yaml: build agents nodejs-24 and nodejs-26

- `build.agent` accepts `nodejs-24` and `nodejs-26`. Node 26 and its image ship neither corepack nor yarn: a build that runs
  `corepack enable` or `yarn` needs `nodejs-24`.
- The names are baked into the toolbox image, so an app can use them once the toolbox image is rebuilt and `toolboxImage` is raised.
- `tools/test_build_agents.py` checks that the schema, `catalog/lib/build-agents.env` and the reference name the same agents.

### broker-image-ci builds, tests and pins the relay image (`relayImage`)

- `relayImage` was the one platform image still built and pinned by hand (`ghcr.io/<owner>/glidepath-relay:p4-48fca37`,
  no digest). `broker-image-ci.yaml` now builds `glidepath-relay` beside the interceptor: on a push to main it builds
  each image whose source changed since the commit it is pinned to (a command's own directory rebuilds that image; `glidepath/broker/internal/`, `go.mod`,
  `go.sum`, the workflow and its `hack/ci/` scripts rebuild both), checks the manifest list holds amd64 and arm64, starts the relay
  by its pushed digest on both (non-root, read-only filesystem, answers `/healthz`; no cluster is needed, so it does not
  prove the relay can read a release record), and commits `sha-<short>@sha256:<digest>` to `relayImage` and
  `interceptorImage` in one commit, applied to main as it is and retried; a run never replaces a pin whose commit it
  does not contain (`hack/ci/pin-image.sh`).
- On a pull request the workflow runs the relay's `go vet` and `go test`, builds both images for both architectures
  without pushing and starts the relay image, with a read-only token.
- The relay's Dockerfile now cross-compiles (`--platform=$BUILDPLATFORM`, `GOOS/GOARCH`) like the interceptor's; before, an
  arm64 build ran the Go toolchain under emulation.
- The first CI build ships everything since `p4-48fca37`: the relay's own Go source is unchanged since then (only its tests,
  which use `example-prod` names, and its Dockerfile), so the differences are the Go 1.26 toolchain and the bumped
  indirect dependencies (`golang.org/x/net`, `oauth2`, `sys`, `term`, `text`). No flag, env var, port or API changed.
- The first run needs write access for the repository on the `glidepath-relay` package. To go back to the old image, set
  `relayImage: ghcr.io/<owner>/glidepath-relay:p4-48fca37` in the values the control-plane Application uses
  (an override in the gitops repository; the next rebuild would pin a new image in the chart's own `values.yaml`).
- Tests: `charts/glidepath-control-plane/tests/platform_images_pin_test.sh` covers `relayImage` (accepts the `p4-` tag and
  the `sha-` form) and `hack/ci/pin-image.sh`.

### tekton-results-relay: verify the Results API's certificate (#357)

- The relay no longer uses `InsecureSkipVerify`. It trusts only `tls.crt` of the operator's `tekton-results-tls` Secret (mounted
  without the private key), checks the host name, needs TLS 1.2+, re-reads the file when it changes (renewal without a restart, pooled
  connections included) and answers 502 without sending its token when the file is missing, empty or unparsable or the server presents
  another certificate. `/healthz` stays 200. Tests (httptest TLS servers) run in `platform-images-ci.yaml`, on pull requests and before
  the image is built on main (go vet, go test -race).
- glidepath-control-plane: the relay's ServiceAccount, Deployment and Service move to `tekton-pipelines` (a pod mounts only its own
  namespace's Secret); `tekton-results-relay.platform-system` becomes an `ExternalName` alias, so glidepath-api needs no change. The
  ClusterRoleBinding subject follows. Rollout: the chart lands first with the old image, which ignores the new mount and keeps working;
  the image is pinned after merge. Upgrade
  step: the Application does not prune on its own, so once the new relay answers, delete the old ones by hand:
  `kubectl -n platform-system delete deployment/tekton-results-relay serviceaccount/tekton-results-relay`. Do not delete the Service of that
  name there, it is the alias. Until then the Application shows OutOfSync. Without Tekton Results the pod waits in ContainerCreating.

### Bot commits carry a DCO sign-off (glidepath#343)

- Every commit the platform makes with `git commit` now has a `Signed-off-by:` trailer with the bot's own name and address, so the `dco` check
  passes on the pull requests the bots open: the onboarding re-sync, the governance-check re-sync, the first-image deploy commit, the resync
  stamp, the release and rollback commits and the manifest bump (all in the catalog), and the image-pin commits the CI workflows push to main.
  New `commit_signoff_test.py` fails when any commit step lacks it. Commits made through the GitHub API are unchanged: GitHub signs them for the
  App and `dco` exempts them.

### clearance-gate: render inputs written to the release record (W-25, PR 2)

- The gate's `joins` result now carries, per environment, the head side's render inputs: chart coordinates with the resolved commit, the
  observability block and `serviceNamespacePattern`. `join-release` validates them and writes them to the release record as `renderInputs`
  and `joinedAt`. Nothing reads them yet.
- Of two gate runs for one release, the later one stands; a release past `proposed` keeps its inputs. `release-record-writes` bounds the
  keys and freezes them after `proposed`.
- The register step now fits its four results into `clearanceGate.resultBudgetBytes` (default 2048). Equal inputs are shared; inputs go first
  when the results do not fit, then the `change-ids` result, then whole joins. Before, more than about eight environments could lose every result.
- The fetch step looks up the commit of the chart baked into the validator image (`git ls-remote`, one call a run, failure tolerated).

### Release PR text and the image-promotion comment name the right retest command

- In a gitops repository in orchestrated mode, the release pull request's text and a failed `image-promotion` comment say
  `/retest gates-`. They named per-gate commands, which start nothing there. Fan-out repositories get the same text as before, except
  that the example is `/retest sast-`, with its dash.

### Toolbox image: built, tested and pinned by CI

- New workflow `toolbox-image-ci`. A change to `catalog/toolbox`, `catalog/lib` or `schemas/cicd.schema.json` builds the toolbox on both
  architectures in the pull request, smoke-tests it, and lists its tool and package versions against the pinned image. After the merge it
  pushes the image and sets `toolboxImage` (tag and digest) in the catalog, app and control-plane charts. It was built and pinned by hand.
- The first image it pins replaces `2026-10-31-checks-only`. It also brings in the `catalog/lib` changes made since then.
- To go back: set `toolboxImage` in the three `values.yaml` files to
  `ghcr.io/jfillman/glidepath-toolbox:2026-10-31-checks-only@sha256:4743f3a97b9d53609d819c9ae3cb35fcb293a7f2bc176bc986e137f899cfec01`
  (docs/admin/toolbox-image.md).

### hack: ruleset script `--mode orchestrated` and a guard (gate orchestration GO-5)

- `hack/apply-guardrail-ruleset.sh` takes `--mode fanout|orchestrated` (default `fanout`, output byte-identical to before). Orchestrated binds
  every required `Glidepath / <gate>-` check to the platform App's id (`--platform-app-id` or `GLIDEPATH_PLATFORM_APP_ID`; refused without one).
- New guard, before anything is applied and in `--dry-run` too: reads the default branch's `.tekton/` (GET only) and refuses with exit 3 a ruleset
  those files cannot report: fan-out files under an orchestrated ruleset or the reverse, a missing required gate file or `pull-request-gates.yaml`,
  a trigger that differs from the shipped one (pre-CG-8), a wrong `generateName`, and any read that fails, is truncated, empty or short. All
  repositories are checked before the first is changed. Fan-out now refuses a repository missing a required gate's file, which it never checked.
- `hack/apply-agent-gates-ruleset.sh` (app repos) names an orchestrated gitops file set instead of advising a resync; its gitops refusal covers both modes.
- Tests: `charts/glidepath-catalog/tests/apply_ruleset_guard_test.sh` (stubbed `gh`, run in `catalog-ci` beside `gate_required_test.sh`).

### glidepath-app: `gates.mode` and the `gates-` gitops template (gate orchestration GO-4)

- New value `gates.mode` (`fanout` default, `orchestrated`; any other value fails the render) and `gates.parallelism` (1-99, default 3). In
  orchestrated mode the gitops repository gets one `.tekton/pull-request-gates.yaml` (new template `gitops-repo-orchestrated/`: generateName
  `gates-`, the CG-8 trigger of the per-gate templates, `cancel-in-progress`, run as `gate-orchestrator`, timeouts 130m/10m/140m,
  `parallelism` from `gates.parallelism`) in place of the eleven `pull-request-<gate>.yaml` files; `pull-request-merged.yaml` stays. The
  onboarding resync adds the one and deletes the eleven in a single PR, and the reverse on the way back: `deliver-onboarding-files` now delivers
  `delivered.txt`'s files when the ConfigMap carries one, and removes only marker-carrying `pull-request-*.yaml` files it no longer delivers
  (never `pull-request-merged.yaml`, a team's own file, or anything outside `pull-request-*.yaml`). Fan-out is unchanged: its rendered output
  is byte-identical to before (checked on three value sets), and the per-gate templates stay in the orchestrated ConfigMap because a cloud app's
  pin-gate files are built from them.
- Orchestrated mode needs `pipelinesAsCode.gitopsRepoProvenance: default_branch` and fails the render without it: the switching resync PR must be
  judged by the `.tekton/` files on `main` to report the checks `main` requires in either direction (docs/admin/release-guardrails.md,
  "Switching modes"). Found against PaC v0.52.0: `cancel-in-progress` is silently a no-op on a Repository with a `concurrency_limit`.
- glidepath-control-plane forwards `gates.mode` and `gates.parallelism` to every app, always both, so an app's `cicd.yaml` can set neither. The admission test's exact-set check now
  includes `gate-orchestrator` (delivered by the new template), and the real template is checked against `cicd-run-shape` and
  `cicd-gate-orchestrator-account`.
- catalog: the advice text follows the mode. A gate child carries `hangar.io/gates-run`; `clearance-gate` and `comment-pr-check-result` read it
  (downward API, `GATES_RUN`) and print `/retest gates-` instead of `/retest <gate>-`; fan-out text is unchanged.
- Fixed in `gate-orchestrator-plan` (not in use yet): `image-promotion` was reported n/a for a rollback, and for a config change judged an image
  release, so such a pull request could have merged before its image was promoted. The plan now decides as fan-out mode does.
- Fixed in the same step: when every gate was green but the promotion had failed or was never asked for, `/retest gates-` started nothing.
  It now runs one gate again (clearance-gate), whose last step asks for the promotion.
- Tests: `charts/glidepath-app/tests/gates_mode_test.py`, `charts/glidepath-catalog/tests/gates_mode_resync_test.sh`,
  `gates_mode_retest_advice_test.py`, `gate_children_admission_test.py`, `cicd_run_admission_test.py`; `hack/ci/build-exemption-cel` also
  asserts the new template's trigger equals the others'.

### catalog: kubectl calls with a deadline reach the API server

- Fixed: `kubectl --request-timeout` in a pod makes kubectl ignore the in-cluster config, so the call went to `localhost:8080` and failed at once.
  `clearance-gate`'s `wait-checks` therefore never waited for the other checks, `cdevent-send` could not read its own run and sent without
  confirming the next stage, and `gate-orchestrator` (not in use yet) could not have created, started or cancelled a child. These calls now run
  under coreutils `timeout`. `kubectl_in_cluster_test.py` refuses the flag in scripts that run in a pod.

### api, broker: dependencies with security alerts, and images built with Go 1.26

- `glidepath-api`: go-jose 4.1.6, gRPC 1.85.0, OpenTelemetry 1.48.0, x/net 0.65.0, x/oauth2 0.36.0. Broker: x/net 0.55.0,
  x/oauth2 0.27.0. The five Go images build with `golang:1.26-alpine` (was 1.22, which no longer gets security fixes).
- Spans keep the operation id as their name. otelhttp's own attributes use the newer OpenTelemetry names
  (`http.request.method` for `http.method`).

### catalog: the `gate-orchestrator` Pipeline (gate orchestration GO-3)

- Orchestrated mode, review fixes: `clearance-gate-fetch`'s `wait-checks` and `clearance-gate`'s `ci` leave out the exact check
  `<PaC application name> / gates-` (the `gates-` run's own check, `in_progress` while `clearance-gate` runs as its child; confirmed against
  Pipelines-as-Code's `GetCheckName`), for each name in `pacAppNames`; without it `clearance-gate` waited for itself and registered nothing.
  `neutralOkJq` reads a completed neutral `n/a...` check of a Glidepath gate as success when the gate is one the stored classification makes
  n/a (`$na`, from `na_json`), in the promotion fan-in, `wait-for-release-guardrails`, `promote`, `detect-bypass-merge` and
  `release-log-emit`: before, a promotion would have been refused as `neutral`. The plan task accepts glidepath-api's `n/a` verdict for an
  n/a claim (it had looked for `success`, so every accepted claim would have become a failed check). Tests: `clearance_gate_checks_wait_test.sh`,
  `promotion_fan_in_test.sh`, `detect_bypass_merge_test.sh`, `gate_orchestrator_test.py`.
- Failure paths of the orchestrator: a skipped gate whose check run cannot be completed runs instead; no child starts, and no registration waits, past
  `run-gates`' time budget; `finalize` tries the child cleanup three times and fails when it cannot list or cancel them (the check runs are closed
  either way). `cicd-gate-children` refuses a child that leaves a `sourceTasks` task (`render`) without `source-runner`.
- Fixed, found at the first sync on a cluster: the API server refused `cicd-gate-orchestrator-workloads` (a `matchConditions` name of 65 bytes, the
  limit is 63), and the Pipeline stayed OutOfSync because its timeouts were not written as Tekton stores them (`10m0s`). `hack/ci/vap-compile` now
  checks the names of a policy's match conditions and audit annotations as well as its CEL.
- New catalog Pipeline `gate-orchestrator` with Tasks `gate-orchestrator-plan`, `gate-orchestrator-run-gates` and `gate-orchestrator-finalize`:
  one PaC run per pull request classifies the head once, posts every gate's `Glidepath / <gate>-` check run as the platform App (n/a gates
  neutral and recorded through `gate-plan`, with `image-promotion-` neutral on a non-release head when promotion is on), runs each applicable gate as
  a child PipelineRun of its existing Pipeline (created Pending, registered with glidepath-api, then started; at most `parallelism` at once;
  `clearance-gate` last), keeps the check runs current, and closes any still open when the run ends, is superseded or cancelled. A retest skips gates
  whose newest check on the head is green. Nothing starts it until the GO-4 gitops template, and fan-out mode is unchanged (docs/admin/release-guardrails.md,
  "Orchestrated mode"). The existing gate Pipelines are reused unchanged: the children still ask glidepath-api for the (stored) classification
  rather than take a plan result on trust.
- glidepath-app: the ServiceAccount `gate-orchestrator` with a Role of PipelineRuns `create/get/list/watch/patch` and `classifications` `get/create`
  in each -cicd namespace (`identity/gate-orchestrator.yaml`).
- glidepath-control-plane: ValidatingAdmissionPolicies `cicd-gate-children` (what the orchestrator may create: a Pending child of a catalog gate
  Pipeline owned by one `gates-` run; and its updates: only `spec.status` of a gate child), `cicd-gate-orchestrator-account` (only the PaC-started
  `gate-orchestrator` Pipeline may name the account) and `cicd-gate-orchestrator-workloads` (TaskRuns and pods that name it come from the Tekton
  controller), Deny from the start (`cicdRunAdmission.gateChildrenRunActions`, `gateOrchestratorAccountActions`, `gateOrchestratorWorkloadActions`,
  `gateWorkloadCreatorUser`, `gateChildrenPipelines`); `cicd-run-shape` admits `gate-orchestrator` as the run account of that one Pipeline
  (`pipelineAccounts`, new `parallelism` parameter) and of no other.
- Tests: `gate_orchestrator_test.py` (the Tasks' real bash against fakes), `gate_children_admission_test.py` (the policies' CEL, with refusals),
  `gate_orchestrator_identity_test.py`; `vap-compile` compiles the new policies.

### control-plane: only PaC may set Pipelines-as-Code metadata on PipelineRuns (GO-3, S-2 c)

- New admission policy `cicd-pac-metadata` (Deny, `cicdRunAdmission.pacMetadataActions`): in a -cicd namespace a PipelineRun
  carrying a `pipelinesascode.tekton.dev/` label or annotation is created only by the PaC controller, and on update such a key is
  added, changed or removed only by the PaC controller, the PaC watcher or the Tekton pipelines controller (new values
  `pacWatcherUser`, `tektonControllerUser`; `pacControllerUser` is reused). Updates that leave those keys as they were (cancel,
  finalizers, status, labels of other prefixes) pass for every identity. Closes the gap where `pipeline-trigger`, which the cdevents
  broker can impersonate, could create a run with PaC labels that no policy checked and get its gate verdict accepted through the
  comment-pr path. Tests: `pac_metadata_policy_test.py` (14), in `pipeline-identities-ci`; compiled by `vap-compile-ci`.

### broker-image-ci: the image bump survives a concurrent push to main

- The bump of `interceptorImage` is applied to main as it is now and retried, as `api-ci` does for `apiImage`. A merge
  landing during the build used to fail the push, so the image was built and never deployed.

### broker: `gate-checks` purpose on `/promoter-token` (gate orchestration GO-2)

- `/promoter-token` serves a new purpose, `gate-checks`: a platform App installation token with `checks: write` and
  `pull_requests: read` only, on the one gitops repository of the caller's namespace (the PaC Repository CR
  `gitops-<app>` beside `<app>`, owner and repo from its `spec.url`, never from the request). Only a ServiceAccount
  named `gate-orchestrator` in an app's CI namespace (`^(app|infra)-[a-z0-9-]{1,62}-cicd$`) may ask; every other
  caller gets 403. It works with `promoter.enabled` off. Nothing calls
  it until the orchestrated gate mode ships (docs/admin/registries.md).

### clearance-gate registers only after every other gate has finished (OPS-7, #335)

- The register step of `clearance-gate` registers a change with Clearance only when `clearance-gate-fetch`'s `wait-checks` ended `complete`, so the first registration of a change carries CI's final `ci` value. Before, a wait that ended `stalled`, `timeout` or `incomplete` registered `ci: pending`; Clearance held the change at tier 2, and a later `/retest` re-registered the same change id at the same tier (#335). Now any other end (or no recorded wait) registers nothing, writes no join, and fails the check: the PR comment and the check's summary name the checks still pending and say to comment `/retest clearance-gate-` once they finish.
- **`wait-checks` stops early for two stall reasons, each after `clearanceGate.checksWait.stallSeconds` (now 600, was 120; `0` never stops early).** (1) A check that has started (`in_progress`) shows no change (status, start time, its output's title and sizes). (2) Every open check is queued, waiting or requested and none is in progress, continuously for the window (it restarts when any check is in progress or the open set or a status changes): at a Pipelines-as-Code `concurrency_limit` of 1 or 2 this gate holds the slot the queued checks need, so waiting the full limit would only fail late. Either ends the wait `stalled` (nothing registered, check fails, pending checks named with the `/retest clearance-gate-` instruction). A queued check that starts before the window ends does not stall.
- `timeoutSeconds: 0`, or a tasks budget the step cannot read, still means no wait; the gate then registers only when the other checks had already completed.
- Tests: `clearance_gate_checks_wait_test.sh` (complete registers; stalled, timeout, incomplete and no recorded wait do not, and fail with the reason; all-queued past the window stalls, a queued check that starts in time does not; a started check's changing output resets the window). The other gate tests' fixtures record a complete wait. Docs: `clearance-gate.md` ("CI's state").

### glidepath-api 0.19.0: a retest skips on Glidepath's own ledger (GO-3 follow-up)

- `gate-plan`'s answer has a new field `headVerdicts`: every gate's newest ledger entry for the commit (verdict, run, when it was created).
- The gate-orchestrator's plan task skips a gate on a retest only when that entry is `success` and the platform App's newest check run
  is green too. Before, the check run alone decided, and anything with the App's token can write one. It asks `gate-plan` on every run
  now, also when no gate is n/a. Without an answer, or without a release record, every gate runs.
- A gate whose start was cut short by the run's time budget closes as `timed_out`, not `failure`.

### glidepath-api 0.18.0: gate verdicts from orchestrated child runs (GO-1)

- `POST /v1/apps/{app}/pipelineruns/{name}/children`: the run-gates task of a `gates-` run registers each child PipelineRun it
  created (name, uid, gate). `POST /v1/apps/{app}/pipelineruns/{name}/gate-plan`: its plan task records n/a for the gates that
  do not apply, each checked against the stored classification and the matrix (else `failure`). Both take only a projected
  token for audience `glidepath-gate-orchestrator`, bound to that one pod, as `api.gateOrchestrator.serviceAccounts` (default
  `gate-orchestrator`).
- `gate-verdict` accepts a verdict from a child run only when its gates- run registered its name and uid; the gate comes from
  the registration and the pull request and commit from the PaC-started parent, never from the child. Fanout runs are unchanged,
  except that a run carrying a gates- run's PaC labels, or a registered child name without its owner, is refused.
- Registrations live in `gate-children-<gates-run>` ConfigMaps owned by the gates- run; the new control-plane policy
  `gate-children-writes` (Deny, `cicdRunAdmission.gateChildrenActions`) lets only glidepath-api write them, write-once.
- `api/openapi.yaml` now validates as OpenAPI 3.0 (seven descriptions with an unquoted comma were parsed as extra keys).

### platform images: `doraExporterImage` and `tektonResultsRelayImage` are pinned by digest (A-35 b, 4/4)

- `platform-images-ci` now writes `doraExporterImage` and `tektonResultsRelayImage` as
  `ghcr.io/<owner>/glidepath-<name>:sha-<short>@sha256:<digest>` (the digest of each pushed multi-arch manifest
  list, read back from the registry) in the control plane's `values.yaml`, and its post-write check compares the
  whole line as a fixed string. The charts use the values as whole `image:` strings. The existing values, with no
  digest, stay valid until the next push that rebuilds them.

### broker image: `interceptorImage` is pinned by digest (A-35 b, 3/4)

- `broker-image-ci` now writes `interceptorImage` as `ghcr.io/<owner>/glidepath-token-review-interceptor:sha-<short>@sha256:<digest>`
  (the digest of the pushed multi-arch manifest list, read back from the registry) in the control plane's
  `values.yaml`. The chart uses the value as a whole `image:` string. The existing value, with no digest, stays valid
  until the next push to main rewrites it.

### api image: `apiImage` is pinned by digest (A-35 b, 2/4)

- `api-ci` now writes `apiImage` as `ghcr.io/<owner>/glidepath-api:sha-<short>@sha256:<digest>` (the digest of the
  pushed multi-arch manifest list, read back from the registry) in the control plane's `values.yaml`. The chart uses
  the value as a whole `image:` string, and the workflow's "never move backwards" check reads the commit out of
  either form. The existing value, with no digest, stays valid until the next push to main rewrites it.

### validate image: `cicdValidatorImage` is pinned by digest (A-35 b, 1/N)

- `validate-image-ci` now writes `cicdValidatorImage` as `ghcr.io/<owner>/glidepath-validate:sha-<short>@sha256:<digest>`
  (the digest of the pushed multi-arch manifest list) in the catalog's and the control plane's `values.yaml`. Both
  charts use the value as a whole `image:` string, which Kubernetes resolves by digest. The existing value, with no
  digest, stays valid until the next push to main rewrites it. Other images follow in later changes.

## v0.1.0 (2026-12-13)

The first versioned release. Until now Glidepath was consumed from `main`; from this release Apron pins a tag by
default (`versions.glidepath`), and a cluster that wants to track `main` sets it in its own `cluster.yaml`. The tag is
a git tag only: Apron reads the control-plane chart, the catalog and the Rekor values from the repository at the tag.
No image, chart package or GitHub Release is built from the tag.

What the tag fixes: Glidepath's code, charts and values. What it does not: image content. Glidepath's own images are
referenced by tag, not by digest: `sha-<commit>` tags that CI writes (the API, validator, interceptor, relay and DORA
exporter images) and a dated tag for the catalog's toolbox image (`toolboxImage`). A registry tag can be pushed again,
so the same release could pull different image bytes; only the Rekor values pin images by digest. Digest pins are
follow-up work.

The entries below are everything recorded since the changelog began; they are the baseline of this version.

### catalog: `agentGates.clearanceCAConfigMap` trusts a named CA for Clearance's URL (SEC-10)

- **Public contract change (chart values).** New `agentGates.clearanceCAConfigMap` (default `""`) and `agentGates.clearanceCAKey` (default `ca.crt`). The ConfigMap must exist in every app's `-cicd` namespace. Set, the steps that call `agentGates.clearanceUrl` (`clearance-gate`, `clearance-gate-fetch`, `agent-gates`, `agent-definitions`, `agent-release`, and the release-source lib the fetch step carries) mount it read-only at `/var/run/clearance-ca` and pass the file to their Clearance `curl` calls with `--cacert`; other hosts keep the system roots. **The value that restores the old behaviour is the default, `agentGates.clearanceCAConfigMap: ""`: the rendered catalog is then byte-identical to before.**
- Tests: new `clearance_ca_test.py` (unset leaves no trace; set mounts exactly the Clearance callers; one rendered Clearance curl call against an https server with a throwaway CA succeeds only with the file). Docs: `docs/admin/agent-gates.md`.

### clearance-gate: plans a head pin and a base pin per environment (glidepath#322, W-25 step 1b)

- **Needs a catalog that already contains step 1a** (the `render-manifests` change that reads `plan.version` and a fifth plan column). Against an older render task a five-column plan is read wrongly and the environment is not rendered. Release 1a first.
- The fetch step now reads the target clusters' policy bundles **before** it plans charts. The head's chart is the Application's pin (the environment's `identity.yaml` chart over the cluster's `defaultChart`, read by the broker), falling back to what `cicd.yaml` names where the broker has no pin; the base's chart is the same pin, falling back to the base checkout's `cicd.yaml`. `cicd.yaml` at head is compared with the pin: a disagreement is `chartParity: differs` and a warning in the register log (Git only; the live Application is not read in this step).
- Charts are fetched once per distinct normalised coordinates (`repoURL|path|chart|targetRevision`), so environments that share a pin share a directory; the baked default chart is reused when the coordinates equal `defaultChart.*` in the catalog values; `valid_chart_source` applies to both pins.
- `plan.txt` is written with five columns, `cluster|env|head_chart|register|base_chart`, and `/work/plan.version` is `2`. Each environment's render inputs record `pinSource` per side (`git`), `headChartFrom`, `baseChartFrom` and `baseChart`.
- `render-manifests` injects `serviceNamespacePattern` and the observability block per side by the `glidepath-app.isDefaultChart` rule against the cluster's current `defaultChart` (the fetch step writes `observability/<cluster>__<env>.inject`), no longer by the chart being the baked `default`. Without that file the old rule applies. The ingest step accepts a fifth plan column. `policy-validation-gate` and `validate-values` are unchanged.
- Not in this step: the live Application read (`liveParity`) and Clearance's render-inputs answer; the base side's pin is not yet the live one.
- Tests: new `clearance_gate_pin_test.sh` (identity pin over cicd.yaml, parity warning, head and base pins differing, two environments sharing one fetch, an object only the head's chart renders is `added`, a four-column plan renders one chart for both sides); plan-line expectations updated in `clearance_gate_protection_test.sh`, `default_chart_revision_test.sh` and `clearance_gate_parity_test.sh`.

### render-manifests: reads the plan's version and a per-side chart (glidepath#322, W-25 step 1a)

- The render task can now render the base and the head of a clearance gate with different charts. It reads an optional `/work/plan.version` (absent is `1`; `1` and `2` are accepted, any other value fails the run and renders nothing) and accepts a fifth plan column, `cluster|env|head_chart|register|base_chart`, only under version 2 (a fifth column under version 1, or a sixth column, is refused; an empty `base_chart` means the head's). A four-column plan renders both sides with the one chart, exactly as before, so with today's fetch (no `plan.version`, four columns) nothing changes. The gate's publish step now copies `plan.version` to the render task's inputs when the fetch writes one.
- Each side's chart now decides the values injected for that side, as `render()` takes them per side. In this step the rule is unchanged: `serviceNamespacePattern` and the observability block are injected when that side's chart is `default` (the baked chart). The `glidepath-app.isDefaultChart` coordinate comparison (repoURL, path, targetRevision against the cluster's current default) is not applied yet: the plan names a chart directory or `default`, not coordinates, so that needs fetch inputs the fetch does not provide until step 1b.
- Rollout: release this catalog before the fetch change that writes column 5 and `plan.version` (an older render task would read a five-column plan wrongly). Tests: `tokenless_render_test.py` (four-column compatibility under no version, 1 and 2; a five-column plan renders the base with `base_chart` and the head with `head_chart`, an object only in the newer chart is absent from the base; unknown version, a fifth column without version 2 and a sixth column are refused).

### clearance-gate: the legacy observability fallback is removed

- A broker whose `/policy-bundle` answer does not advertise `clusterDefaults` (older than #319) now fails the environments of every cluster other than the control-plane cluster closed, with the reason `the broker is too old: ... does not advertise clusterDefaults`, instead of rendering with the cluster's block and the control-plane ConfigMap's runtime. The control-plane cluster's environments still render from the `glidepath-observability` ConfigMap against an old broker, so a successful control-plane render does not show the broker meets the prerequisite. The `clearance-gate: broker has no clusterDefaults; using legacy observability fallback (glidepath#319)` line, the register step's matching WARNING and the `legacyFallback` field of the render inputs are gone. This is step 3 of #319's rollout; upgrade the broker image before taking this catalog.

### clearance-gate renders with the observability inputs Argo CD injects, or fails closed

- The gate's tree differed from the deploy-time one when its render lacked `observability.runtime` (two OpenTelemetry pod annotations), so a second approval was needed (#319). The fetch step now builds each registered environment's observability block per environment: namespace and instrumentation from the destination cluster's `cluster-defaults.yaml`, the runtime from the environment's `identity.yaml`, both read by the broker (`/policy-bundle` takes an optional `app`, answers `clusterDefaults`, `defaultChart` and `identity`; new optional `policyValidation.tenantsRepoURL`). The control-plane ConfigMap's runtime is no longer applied to other clusters. Against a broker that answers `clusterDefaults`, an unreadable file or no identity for a non-control-plane cluster fails that environment's render and nothing is registered; an older broker keeps the previous behaviour with a greppable warning (`clearance-gate: broker has no clusterDefaults; using legacy observability fallback (glidepath#319)`) until a follow-up removes it. The register step logs the render inputs and every object digest, and warns when the Application pins a different chart than the one rendered. Rollout: merge; release the broker image and set `policyValidation.clusters.<cluster>.tenantsRepoURL`; then remove the fallback.

### image-promotion reports n/a on a PR that is not a release PR

- With catalog `promotion.enabled`, `image-promotion-` is a required check but has no `.tekton` file: only the promotion fan-in (the `promotion-ready` step of `comment-pr-check-result`) starts it, and only on a release PR whose required gates are green. A docs-only, onboarding-resync or Release Record PR (all ten gates green) therefore stayed BLOCKED on a check nothing would ever report. The fan-in now posts `<pipelinesAsCode.applicationName> / image-promotion-` as a completed check, conclusion `neutral`, titled `n/a: not a release PR`, on exactly the PRs it already decides are not releases (the change kind, or with no answer from glidepath-api the `release-*` branch rule, or a PR that changes no `<cluster>/<env>/release.yaml`). It posts once per commit (it reads the commit's `image-promotion-` runs first) with the platform GitHub App's own installation token, and a release PR never gets it: its real check is the promote run's. It is posted only on a confirmed result: glidepath-api answered with a non-release kind, or the commit-bound proof (its tree and its merge base's tree, compared by blob SHA) shows no release file changed. With no answer from glidepath-api the `release-*` branch rule still stops a promotion but posts nothing, and an unreadable or incomplete file list posts nothing. An n/a is never read as "already promoted" and does not count as a promotion attempt.
- `glidepath-catalog.neutralOkJq` reads that n/a (and only that: `image-promotion`, title starting `n/a`) as success for `detect-bypass-merge`, `release-log-emit`, the fan-in and `wait-for-release-guardrails`, so a merge past it is no bypass.
- Tests: `promotion_fan_in_test.sh` (release PR gets none and still asks for promotion; each not-a-release path gets one neutral n/a; once; a failed post never fails the gate; neutralOkJq). Docs: `github-ruleset.md`, `registries.md`.

### SEC-5b: pipeline-runner reads ConfigMaps only (glidepath#315)

- **Breaking for an app still on the old catalog settings.** The glidepath-app chart cuts the `pipeline-runner` Role to `get` and `list` on ConfigMaps (was `get, list, create, patch, delete`). An app whose catalog is still on `promotion.gateLedger.writer=direct` or `gateReports.transport=configmap` breaks after this: its gate-ledger patch and its gate-report ConfigMap create get a 403 (set them to `api` and `log`, the SEC-5a defaults, and run glidepath-api 0.14.0 or later, before the app chart rolls out). Merge and roll this after SEC-5a is live on every cluster's catalog: a new app chart on a catalog without SEC-5a has its outcome and rollback runs refused.
- `release-outcome-trigger.yaml` and `release-rollback-trigger.yaml` always map `itsm-close` and `itsm-close-rolled-back` to `release-record-writer` (they were mapped only with `itsm.enabled`, leaving them on `pipeline-runner` otherwise). `itsm.enabled` is still accepted and now changes nothing; the control plane's `itsm.enabled` that forwards it is likewise ignored.
- Tests: `pipeline_least_privilege_test.py` asserts `pipeline-runner` has no ConfigMap write verb and that neither close task maps to it, whatever the values. Docs: `security.md`.

### SEC-5a: the catalog defaults to the gate API and to logs; the ITSM close tasks are always present (glidepath#315)

- **Needs glidepath-api 0.14.0 or later.** `promotion.gateLedger.writer` is now `api` (was `direct`) and `gateReports.transport` is `log` (was `configmap`): with them the catalog's tasks write no ConfigMap as `pipeline-runner` for gate verdicts or gate reports. An app on an older glidepath-api fails its gate-verdict step with a 404. **To keep the old behaviour**, set `promotion.gateLedger.writer=direct` and `gateReports.transport=configmap`.
- `release-outcome-notify` and `release-rollback-notify` always contain `itsm-close` and `itsm-close-rolled-back`, with a `when` on the change-management provider (Skipped while `itsm.provider` is `none`; they rendered only with a provider before). The `itsm-change` Task they call is now always rendered too: Tekton resolves the taskRef of a Skipped task. An app chart that maps these tasks (`itsm.enabled`) is no longer refused where the catalog has no provider, which is what lets the app chart map them unconditionally later (SEC-5b).
- `gate_report_from_log` passes the pod's log through `redact_secrets` before it picks out the report lines (the credentials test, which now renders the log transport by default, requires it).
- Tests: `sec5a_catalog_defaults_test.py` (new, catalog CI); `itsm_test.sh`, `gate_report_log_test.sh`, `promotion_fan_in_test.sh` and `comment_signature_marker_test.sh` now name the old values where they test the old behaviour. Docs: `api-compat.md`, `policy-validation.md`, `security.md`.

### clearance-gate waits for the other checks before it registers (I-94)

- **`wait-checks`**, a new step of `clearance-gate-fetch` between `fetch` and `publish`: it re-reads the PR head's check runs every `clearanceGate.checksWait.intervalSeconds` (15) until none is open, for at most `timeoutSeconds` (1200), and never past the PipelineRun's `timeouts.tasks` less `reserveSeconds` (360). It stops early when every open check has been queued, none in progress, for `stallSeconds` (120): a Pipelines-as-Code concurrency limit holding them behind this run. Before, `checks.ci` was read while the gates that started with it were still running, so every image release PR was registered `ci: pending` and held at tier 2 for `checks:ci` (gitops-backstage#349). A wait that ends with checks open registers `ci: pending` as before, and never fails the gate. Every page of check runs is read; a list that could not be read in full ends the wait `incomplete`, which registers `ci: pending`. A tasks budget it cannot read means no wait.
- `image-promotion-` is no longer waited for or counted in `ci`: the promotion fan-in starts it only after the required gates (this one where required) are green.
- The PR comment states each reason above tier 1 in plain words under the table (for `checks:<names>`, each check's value and cause: the open or failed checks, and how the wait ended).
- `OT/gitops-repo/pull-request-clearance-gate.yaml`: `timeouts.tasks` 30m (was 14m), `pipeline` 34m. A repo reaches it on its next resync; until then the wait fits the old budget.
- Tests: `clearance_gate_checks_wait_test.sh` (new, catalog CI). Docs: `clearance-gate.md` ("CI's state").

### Resync through a PR, not a push to main (CG-10)

- **`POST /v1/apps/{app}/onboarding/resync`** and its fleet form **`POST /v1/onboarding/resync`** (glidepath-api 0.17.0, tier T2, platform admin: verb `resync` on `onboarding.glidepath.hangar.io`, the new `glidepath-api-onboarding-admin` ClusterRole bound by `api.onboardingAdmins`). They start the app's new `resync-onboarding` run (TriggerTemplate in glidepath-app, Pipeline `resync-pr` and Task `propose-resync` in the catalog), which opens a pull request on the app repository that changes one line of `cicd.yaml`, `# glidepath-resync: <version>`. A person merges it and the existing push trigger fires `onboarding-resync`: a reviewed merge Clearance can vouch for, instead of the direct push to `main` the old procedure told admins to make. The API pushes and opens nothing.
- `api.catalogVersion` (control plane chart) is the stamp a request without a `version` writes. Idempotent by `Idempotency-Key`; one open PR per version; an already-stamped `cicd.yaml` is left alone.
- Not here: option (b), the API creating the `onboarding-resync` run itself. Tests: `server` onboarding tests and `onboarding` (Go), `propose_resync_test.sh`, the app-chart checks-only fixture. Docs: `api.md`, `onboarding-mechanics.md`; `api/openapi.yaml` and the contract regenerated.

### Every gitops gate runs on every PR to main (CG-8, CG-9)

- Every `OT/gitops-repo/pull-request-<gate>.yaml` carries one trigger, `event == "pull_request" && target_branch == "main"`: no `release-*` branch clause, no changed-file predicate (clearance-gate and values lose theirs; the deployable-files predicate lives in the classifier). A PR that changes nothing deployable (onboarding resync, Release Record, docs, `.tekton/`-only) classifies as no-op and every gate but `agent-gates` reports n/a, so every required check reports on every PR and the guardrail ruleset can be enforced.
- The I-85 timeouts (`tasks >= finally + check budget`, `pipeline >= tasks + finally`) already held in every template; they are now a CI lint.
- `hack/ci/build-exemption-cel` asserts the eleven gitops gate triggers are identical and fire for `release-record-*`, `.tekton/`-only, `releases/`-only and docs-only PRs, and runs the timeout lint over every onboarding template.
- Rollout: templates reach an app's gitops repo on its next helm upgrade and a resync PR. Re-run `hack/apply-guardrail-ruleset.sh` only after every resync has merged. Docs: `release-guardrails.md`, `clearance-gate.md`, `github-ruleset.md`.

### itsm on a config change: protected requires a change request, unprotected is n/a (CG-6)

- **Narrowing.** `itsm` has `narrow: { config: [unprotected-environment] }`. The classify step reads each changed environment's protection through `files/lib/protection.sh` and adds `protected` to the classification it holds (glidepath-api does not store it): with a Clearance on the cluster, or a `cicd.yaml` that is missing or unreadable, nothing is known and everything counts as protected, so `itsm` runs; with no Clearance an environment is unprotected only when `cicd.yaml` says `production: false` (exactly), and the change is n/a only when every environment it changes is. An image release, a rollback, a render-check config change and any doubt always run.
- **Ledger.** glidepath-api's `gate-verdict` accepts the run's n/a for a run-attested reason (only `unprotected-environment`) when it can check everything else: a stored config classification judged config, the matrix row `run` for config and naming that reason, the run's claim from glidepath-api.
- **`itsm_create config`**: a `normal` change `Config change <app> <env>` with no image line and the release id as `correlation_id`; the provider contract now carries `correlationId`. `open-release-pr` does not take `release-kind: config` yet (CG-7).
- **Marker correlation check.** A change found through the PR body's marker must have been created for an environment the PR changes (its correlation id `<release>:<cluster>/<env>` against the PR's files, or the cluster's `base.yaml`); a change for another environment or with a malformed id is refused, and so is a PR whose files cannot be listed. A change with no correlation id passes with a warning, as before.
- Not here: the config-change action that creates the change (CG-7), asking Clearance for per-environment protection before a change is registered (a read for that does not exist; until it does, a cluster with a Clearance runs `itsm` on every config change). Tests: `itsm_test.sh`, `change_kinds_test.sh`, `gateverdict` (Go). Docs: `change-management.md`, `release-guardrails.md`.

### provenance judges a config change's own PR (CG-5)

- **`verify-gitops-change`** is the `provenance` gate's config variant. For a head judged a config change (the classify step's new result `judged-kind`: a config change that needs no render check, from glidepath-api's answer for this head) the app commit and the SLSA half do not apply; the check passes when every commit of the gitops PR is gitsign-signed by an allowed signer, or, where the app's policy enables the GitHub-merge path, when the final head has `requiredApprovals` approvals from `allowedMergers` other than the author (strict mode: gitsign only). Otherwise it fails naming the commits and the policy. Every other judgement, and every doubt, keeps `verify-commit-signature` and `verify-image-provenance` as before.
- **`verify-gitops-merge`**, a new task of `bypass-merge-check`: after a config PR merges, the merge commit must be signed with GitHub's pinned web-flow key and `merged_by` must be in `allowedMergers`, unless the provenance comment shows every commit was gitsign-verified; anything else is announced as a bypass (Slack, not silenceable). It judges nothing but a config change; an unanswered classification is not judged. The web-flow key check is one shared function now (`glidepath-catalog.webFlowVerifyShell`), used by `verify-commit-signature` too.
- **The proposer** (PR author login and kind: person, agent, bot) is in the task results and in the PR comment's `<!-- glidepath:signature -->` line (`path: gitops-pr`, `via`).
- Not here: the Clearance verdict as the proposer's kind and the `On-Behalf-Of` initiator (CG-7), the proposer on the release record and in Tower (CG-7). Tests: `verify_gitops_change_test.sh`, `verify_gitops_merge_test.sh`, `change_kinds_test.sh` (`judged-kind`). Docs: `commit-signing.md` ("A config change").

### The gate ledger and every reader say n/a, never a pass (CG-4)

- **Ledger.** A gate that does not apply to the PR head's change kind is recorded as `n/a`, not `success`. glidepath-api's `gate-verdict` route never takes the run's word for it: when the run's classify step claims `n/a`, the route checks it against its own stored classification of the head and the `release-guardrails` matrix (the same judged kind, effective value and narrowing as the Pipelines); agree records `n/a`, anything else records `failure` with the reason "classification mismatch" (including no stored classification, no matrix, a fallback run). The direct ledger writer in `comment-pr-check-result` applies the same rule through a `GET` of the classification.
- **Fan-in.** `n/a` is satisfied. The skip "branch is not `release-*`" becomes "kind is not `image-release` or `rollback`" (with no answer from glidepath-api the old branch test stands). The verdict is now recorded before that skip, so an n/a gate of a config change says n/a in the ledger.
- **Readers.** `promote` PROM-03 logs and snapshots `gate=n/a` into the promotion attestation; `detect-bypass-merge` skips and lists a gate that is n/a for the merged head's kind (a missing check for a gate that applies is still a bypass); `release-log-emit` records conclusion `n/a` and a `changeKind` field and never sets `bypass` for it; `wait-for-release-guardrails` treats n/a as satisfied; the release PR's gate table has one column per change kind. All fail closed: no answer from glidepath-api means no gate is n/a.
- `promote` needs to be answered by glidepath-api to show n/a: add `glidepath-promoter` of the catalog namespace to `api.readers.serviceAccounts`; without it the gates read as their checks say, as before.
- Not here: Tower's Release Record and gate counts (CG-7). Tests: `gateverdict` (Go), `promotion_fan_in_test.sh`, `promote_test.sh`, `detect_bypass_merge_test.sh`. Docs: `registries.md`, `release-guardrails.md`, `api.md`, `release-log.md`.

### clearance-gate starts again: the Task is split in two (place-scripts argument limit)

- Since CG-3 the `clearance-gate` Task could not start: Tekton's `place-scripts` init container gets every script of a pod in one `sh -c` argument, Linux caps one argument at 131072 bytes, and with the `classify` StepAction inlined the Task's came to 131559 bytes on eks-dev (`exec /bin/sh: argument list too long`, before any step ran). The CI guard read only the Task's own `script:` fields and missed the StepAction.
- The Task is now two: **`clearance-gate-fetch`** (`classify`, `fetch`, `publish`; estimated 53480 bytes, 41% of the cap) and **`clearance-gate`** (`ingest`, `admission`, `register`, `report`; 77264 bytes, 59%). `clearance-gate-check`'s pipeline task `fetch` runs the first, `register` / `register-advisory` / `render-check` the second. Pipeline task names, accounts (both `clearance-gate`), the `cicdRunAdmission` lists, params' behaviour (`phase`, `render-only`), results and the workspace (the same `trusted/` and `rendered/` subPaths, the run marker) are unchanged; the decide Task no longer mounts the GitHub-installation and policy-bundle tokens, and its workspaces are no longer optional. One more pod per gate run.
- No onboarding resync: the gitops repos' `.tekton/pull-request-clearance-gate.yaml` names only the Pipeline and pipeline task names, which did not change.
- Test: `charts/glidepath-catalog/tests/task_script_size_test.py` now inlines every StepAction a step refers to, adds Tekton's default preamble, and fails over 75% of 131072 (was 120000 of the Task's own scripts); the clearance-gate tests render both Tasks.

### Release gates run, advise or report n/a by the kind of change (CG-3)

- Every release gate Pipeline now runs a `classify` step first: it asks glidepath-api for the PR head's change kind (`POST /v1/apps/{app}/pulls/{n}/classification`) and reads the gate's row of the `release-guardrails` matrix. The result `applicability` (`run`, `advisory`, `n/a`) replaces the content gates' `rollback-eligible` `when`s: hard tasks run on `run`, `-advisory` copies on `advisory`, and on `n/a` only a green `not-applicable` task runs. The step runs inside each gate's existing first task (no extra pod), except provenance, which gets a small `classify-change` task.
- n/a gates share one "Change classification" PR comment (one line per gate, upserted by a marker, written only for the current head) instead of one comment each; a gate that runs keeps its own comment. In the gate ledger an n/a run still records `success` until CG-4.
- Narrowing: a registry entry's `narrow: { <kind>: [<reason>...] }` turns `run` into `n/a` when a fact of the classification holds. `values` narrows on a config change with no values, release or base file (`no-values-file`, from the classifier's new `envs[].fileClasses`). Refused at render: narrow on sast or provenance, for image-release, from a kind that is not `run`, an unknown reason, or per cluster.
- Fail closed: when glidepath-api does not answer, a gate is judged as for an image release (every gate runs, as before), with extract-promoted-image's rollback rule kept as the local fallback for an eligible rollback. A config change that needs a render check is judged as an image release until the render backstop exists, and a release pin PR on an app's source repository is never classified.
- The content gates refuse a PR head with more than one distinct new image where they run (spec Q8).
- glidepath-api 0.16.0: the classification lists each environment's `fileClasses` (classifier `glidepath-api/changekind 2`). glidepath-app grants `classifications` get/create to the `clearance-gate` and `release-record-writer` task accounts (the clearance gate's fetch and itsm-gate run the step).
- Triggers are unchanged (CG-8): today's release PRs (image releases and rollbacks) run exactly as before.
- Test: `charts/glidepath-catalog/tests/change_kinds_test.sh` (catalog-ci); `gate_required_test.sh`, `rollback_eligibility_test.sh`, `itsm_test.sh`, `clearance_gate_parity_test.sh`, `tokenless_render_test.py`, `pipeline_least_privilege_test.py` and the changekind Go tests updated. Docs: `docs/admin/release-guardrails.md` "Change kinds", `docs/admin/api.md` "Change classification".

### Release gates know what each kind of change needs (CG-2, data only)

- Every `releaseGuardrails` entry now resolves a `kinds` row: `run`, `advisory` or `n/a` for each change kind glidepath-api's classifier returns (`image-release`, `rollback`, `config`, `no-op`). The class sets the defaults (content: run, advisory, n/a, n/a; integrity, process and approval: run, run, run, n/a), an entry's `kinds` map overrides them (`agent-gates`, `agent-identity` and `agent-scope` run on a no-op PR; `image-promotion` is n/a on a config change), and `required: false` composes on top as advisory.
- Locks fail the chart render: no gate n/a for `image-release`; `sast`, `provenance` and `image-promotion` must run on it; `provenance` is never n/a for `rollback` or `config`; an unknown kind, value or class, or a per-cluster `releaseGuardrailOverrides.<gate>.kinds`, is refused.
- New ConfigMap `release-guardrails` (`matrix.json`) in the catalog namespace, readable by the `rbac.readOnlyGroup` group (default `system:serviceaccounts`, every ServiceAccount), publishes the effective matrix for glidepath-api and Tower. The generated contract's `gates` carry `kinds` too.
- No gate behaves differently: the Pipelines and triggers do not read the matrix until CG-3. The only other rendered change is `deliver-onboarding-files`' `RELEASE_GUARDRAILS_JSON`, which now carries each gate's `kinds` (it reads only names and targets).
- Test: `charts/glidepath-catalog/tests/gate_required_test.sh` (the matrix under the default, cluster overrides, Clearance's App, promotion and a per-app exception; every lock and refusal; the contract against the chart). Docs: `docs/admin/release-guardrails.md` "Change kinds", `docs/admin/contract.md`.

### App-repo checks no longer time out in `finally` (I-85)

- `Glidepath / cicd-validate-` went red with `PipelineRunTimeout` ("tasks failed to finish within 5m0s") although the check succeeded: Tekton counts `finally` (`comment-pr`, 3m21s on a loaded cluster) against `timeouts.tasks`. The app-repo `cicd-validate` template now sets tasks 9m / finally 4m / pipeline 13m (was 5m/4m/10m); the app-repo `agent-definitions` and `agent-gates` templates and the gitops-repo `agent-gates` template, with the same flaw, are 11m/4m/15m (was 5m/4m/10m). The rule is `docs/admin/release-guardrails.md` "Timeouts: always split tasks/finally".
- Test: `charts/glidepath-app/tests/onboarding_timeouts_test.py` (app-chart-ci). Existing repos get the files by an onboarding resync (`docs/admin/onboarding-mechanics.md`).

### The clearance-gate runs on every PR that changes deployable content (I-84 option (a))

- A gitops repo's `.tekton/pull-request-clearance-gate.yaml` started only for `release-*` branches, so a hand PR from any other branch (a staging replicas change from a `<user>-patch-1` branch) ran no Clearance gate. It now starts for every PR to `main` that is not `release-record-*` and either comes from a `release-*` branch (unchanged) or changes deployable content: any `values*`, `release*`, `base*` or `kustomization*` YAML file, a `Kustomization` file, or any YAML or JSON file two directories deep, never under `.tekton/` or `releases/`. The filter errs on the side of running; a PR that changes no environment is green with "nothing to register".
- The other release gates stay release-branch-only. The gate itself needed no change: a PR with no release record is registered with its author as the proposer, and the tier comes from the rendered diff.
- Test: `hack/ci/build-exemption-cel` now also evaluates the template's trigger with cel-go against 20 PR events. Docs: `docs/admin/clearance-gate.md` "How it runs". Existing gitops repos get the file by an onboarding resync (`docs/admin/onboarding-mechanics.md`).

### A cancelled test run no longer chains (I-71)

- test's `testcaserun.finished` is sent pass or fail, with `outcome` from the content template's `$(tasks.status)`. Tekton reports `Completed` for a run cancelled (`CancelledRunFinally`) or stopped (`StoppedRunFinally`) before any task failed, and the from-test Trigger accepts `Completed` (a passed run with a when-skipped task, I-52), so a cancelled test run started the release stage. The 2026-10-12 fix (stage-debrief's resolve step reports `Cancelled`) skipped the domain event of every other stage, but test's is never skipped.
- stage-debrief's resolve step now sets the content's `outcome` to `Cancelled` too, and `cdevent-send` replaces a content `outcome` of `Succeeded` or `Completed` with the stage status whenever that status is neither (a second guard). The Trigger is unchanged: it chains on `Succeeded` or `Completed` only, so a when-skipped pass still chains and `Failed` and `Cancelled` do not. With I-68's delivery confirmation nothing changes: a cancelled stage already waited for no next run.
- Test: `charts/glidepath-catalog/tests/cancelled_test_no_chain_test.sh` (catalog-ci `chain-delivery`): cancelled, stopped, when-skipped pass, pass, failed, and the `cdevent-send` guard alone. Docs: `docs/admin/chaining.md`.

### Stage chaining is at-least-once (I-68)

- The broker acks a domain event (202) before any Trigger runs. Under load on hangar-dev an interceptor call timed out, and the next stage (for example flight-api's `ci-2-test` to `ci-3-release`) was never created, while the sender logged `broker ack`. stage-debrief's `domain-event` step now waits for the flow's next PipelineRun (`<flow>-<i+1>-<stage>-<chain_slug>-<context.id>`, selected by `hangar.io/flow` and `hangar.io/step-index`). While it is missing, the step re-sends the same event, up to 3 times, with waits of 30s, 60s, 90s and 120s (5 minutes in all).
- No duplicate run. Every send carries the same `context.id`, and the next step's Trigger names its PipelineRun from that id, so a second create is refused with `AlreadyExists` while the first run exists. Completed runs are kept at least an hour (Tekton Results' 1h grace on hangar-dev), and re-sends stop after 5 minutes. A delivery arriving after that run was deleted could create it again; none is expected, since the sink handles an event within its 30s timeout.
- When the next stage never starts, the step fails, and with it the stage. `explain` reports this as the new known failure `ChainNextStageMissing`.
- No wait happens for a flow's last step, a failed or cancelled stage, or a run outside a flow.
- New `cdevent-send` params: `confirm-successor` (default `"false"`; stage-debrief sets `"true"` for the domain event only), `confirm-wait-seconds`, and `confirm-resends`. No toolbox image change and no new RBAC: `pipeline-runner` already lists PipelineRuns.
- Test: `charts/glidepath-catalog/tests/chain_delivery_test.sh` (catalog-ci `chain-delivery`). Docs: `docs/admin/chaining.md` "Delivery confirmation", known-gaps #46.

### cdevents-broker-auth: tolerant probes and resource requests (I-69)

- The broker Deployment restarted 15-17 times on hangar-dev: its liveness probe (default 1s timeout) lost to node-wide stalls, and each restart made the Tekton EventListener's interceptor calls time out, dropping stage-chaining events (I-68). Liveness is now `timeoutSeconds: 5`, `periodSeconds: 20`, `failureThreshold: 6` (a wedged process is still restarted, after about 2 minutes). A readiness probe is new (3s timeout, 10s period, 3 failures). Requests are `cpu: 20m, memory: 32Mi`, with a `128Mi` memory limit and no CPU limit. The vendored `tekton-triggers-core-interceptors` is not patched by this repo and is unchanged.
- Chart: `charts/glidepath-control-plane/templates/broker/interceptor.yaml`.

### The gates' chart lookup fails closed (I-57)

- `clearance-gate`, `policy-validation-gate` and `validate-values` discarded the chart lookup's output and errors (`2>/dev/null || true`) and read an empty result as "the default chart" (the W-49 builder hit it in a test, glidepath#291). A lookup error, an empty result, or an empty `DEFAULT_CHART_REPO_URL`/`DEFAULT_CHART_PATH`/`DEFAULT_CHART_REVISION` input now fails the task with a message naming the input or setting at fault. The app's `cicd.yaml` read feeding the lookup is fail-closed too (CodeRabbit): HTTP 200 is read, 404 is an app without a `cicd.yaml` (the default chart, as before), and any other failure (network, auth, 5xx) fails the task. So does a read token that cannot be minted (CodeRabbit): without one a private `cicd.yaml` answers 404, which would read as absent. The token broker can flake under hangar-dev load (I-54); that now fails the gate closed, and `/retest` recovers it instead of reading as an empty `cicd.yaml`. An environment whose `cicd.yaml` names no chart is unchanged: it is the default chart. `validate-values` checks them even when the app has no `cicd.yaml` (CodeRabbit). The real Tasks always set these inputs, so nothing changes today.
- docs/admin/release-guardrails.md, "The values gate". Test: `default_chart_revision_test.sh` section 4 (lookup error, unset input, valid "no chart").

### The default chart is the cluster default at its pinned revision (W-49)

- `clearance-gate`, `policy-validation-gate` and `validate-values` treated an environment whose chart names the default chart's repository and path as the default chart whatever its `targetRevision`, and rendered or validated it with the chart baked into the validator image (glidepath#289, CodeRabbit). It failed closed (the rendered tree does not match at sync), but the check was wrong. The default chart is now the default repository, path **and** `defaultChart.targetRevision` (as `glidepath-app.isDefaultChart` already compares); another revision is an own chart, fetched at that revision and rendered with it, as any own chart is. A chart spec that changes only `path` now inherits the default revision instead of fetching `main`, as Argo CD renders it.
- One source of truth: the fetch steps get `DEFAULT_CHART_REVISION` from `defaultChart.targetRevision`, the value the validator image's tag is made from (`glidepath-catalog.validatorImage`, now the one definition of the four Tasks' `validator-image` default). With `valuesValidatorImage` set, its tag says nothing about the chart inside it: new value `valuesValidatorChartRevision` must declare the revision it bakes, equal to `defaultChart.targetRevision`, or the catalog render fails. No cluster sets `valuesValidatorImage` today.
- `policy-validation-gate` and `validate-values`: an environment `deploy.environments` does not list now gets `deploy.chart`. Their chart selector yielded nothing for it, so the default chart (clearance-gate was fixed in #289).
- docs/admin/release-guardrails.md, "The values gate". Test: `charts/glidepath-catalog/tests/default_chart_revision_test.sh` (new, in catalog-ci `policy-validation`).

### W-48: a platform release-file commit is recognised by who pushed it, not by its committer

- `clearance-gate`'s release source (`files/lib/release-source.sh`, step 3b, condition 2) no longer checks a deploy commit's committer. GitHub signs an App's API commit with GitHub (`web-flow`) as committer, so the old check never passed (flight-api `ce1f7f7`, the first deploy after glidepath#290, stayed unvouched). The commit's author is not used either: anyone with write access can create a web-flow-signed commit naming the App's bot as author. Condition 2 now reads GitHub's repository activity (`GET /repos/{owner}/{repo}/activity`): the commit must be the new tip of a `push` to the released branch, moved from its first parent, whose actor is the pipeline's App (typed `Bot`). At most 10 pages of 100 of the App's pushes are read. Anything else, or a log that cannot be read, keeps the commit counted. docs/admin/clearance-gate.md, "Platform release-file commits"; known-gaps #45.
- Tests: `clearance_gate_release_source_test.sh` section 15 (a forged-author web-flow commit pushed by a person, another bot, a User-typed actor, another branch, a force push, another parent, paging and the page cap, an unreadable log); `release_file_commits_test.sh` checks the one-commit, no-force ref update the gate looks up.

### Platform release-file commits no longer block a production release

- `deploy-manifests` now commits a Ground environment's release file through GitHub's Git Data API with the App's installation token, and no author or committer. GitHub signs that commit, and its committer is the App's bot. It no longer runs `git push`. It still retries, and when main moves between the clone and the ref update (a 422, not a fast-forward) it re-clones and commits again, at most 3 attempts. The Argo CD refresh and the wait are unchanged.
- The `clearance-gate` release source (`files/lib/release-source.sh`) leaves a commit no PR contains out of `noPr` only when all four hold. GitHub verified it. Its committer is the pipeline's App (`clearanceGate.pipelineLogins`, or else the release PR's Bot author). Its full diff against its first parent has only resolved release files. None of them is the released environment's. The comment lists these commits on their own line, "platform release-file commits, not counted". When an environment is itself released, commits to its own release file stay counted.
- Unvouched commits (clearance#213): when the only cause of an `unknown` proposer is commits no merged PR contains (every source PR vouched for, a human named), the change carries `provenanceReason: unvouched-commits` and `unvouchedCommits` (the noPr left after the skip above), and Clearance holds it at tier 3 for two people. A source PR that is itself unknown sends `unrecorded-agent` (denied). Anything else sends nothing. A core that refuses the fields as unknown gets the change again without them, which is denied as before (fail closed), and the comment says so. The register step now allows three fallbacks instead of two.
- The `DG-PROVENANCE` note under a denial now names the actual cause (commits no PR contains, an unresolved source, or the agent case) instead of always naming the agent case. docs/admin/clearance-gate.md, "Platform release-file commits".
- Tests: `charts/glidepath-catalog/tests/release_file_commits_test.sh` (new, in catalog-ci `policy-validation`), and section 15 of `clearance_gate_release_source_test.sh`.

### I-1 interim guard: a flow may not have two release steps

- `validateFlows` (glidepath-app) now refuses a flow with more than one `release` step, naming the flow and both steps. A release record is named per release chain (one flow), so two release steps wrote the same record and the second overwrote the first's PR, image and state. The owner chose this interim guard (option a, strip Y-41); per-environment record names (option b, hangar `specs/plans/i1-release-record-per-env.md`) stay deferred and would lift the limit. A scan of the 14 onboarded apps' `cicd.yaml` found at most one release step per flow. docs/user/cicd-yaml-reference.md, "How flows work". Test: `charts/glidepath-app/tests/test_roles_test.py`.

### W-8: api-compat and policy-validation hand their report over in the step log (`gateReports.transport`)

- New catalog value `gateReports.transport` (`configmap` default: renders byte for byte as before; `log`). With `log`, `api-compat-gate` and `policy-validation-gate` write no ConfigMap: the full report goes into the gate step's own log as `glidepath:gate-report` lines (gzip + base64 chunks; their digest also goes to a new `report-digest` Task result), and `comment-pr-check-result` reads it from the TaskRuns of its own PipelineRun that run that gate's Task (step container `step-check` / `step-evaluate`), only the set that result names, never from a ConfigMap. Its log excerpts drop those lines. No new right, audience or endpoint; `pipeline-runner`'s `pods/log` read (kept by T4) does it. These were the last `pipeline-runner` ConfigMap writes once `promotion.gateLedger.writer` is `api`, so W-8 step 6 can remove `create`, `patch` and `delete` on ConfigMaps after both switches. `clearance-gate`'s report is unchanged. docs/admin/security.md, "Pipeline identities".
- Tests: `charts/glidepath-catalog/tests/gate_report_log_test.sh` (new, in catalog-ci), log-mode cases in `api_compat_test.sh` and `policy_validation_test.sh`.

### W-8: glidepath-api writes the gate ledger (`POST /v1/apps/{app}/pipelineruns/{name}/gate-verdict`)

- New glidepath-api route (API 0.14.0): records a gate run's verdict in the release record's gate ledger as glidepath-api's own account. Only the run's own `comment-pr` pod may call it, with a projected token for the new audience `glidepath-gate-verdict` (TokenReview with that audience, then the token's pod claims); the verdict, PR, commit and gate are derived from the PipelineRun and its TaskRuns, never from the request; one write per run (`gateRun.<sha12>.<gate>`), an older run never overwrites a newer one; resourceVersion CAS as before. docs/admin/api.md, "Gate verdicts".
- glidepath-app: Role `glidepath-api-gate-ledger` (`configmaps` `patch` only) in each app's `-cicd` namespace for `platform-system/glidepath-api`. Control plane: `gate-ledger-writes` ValidatingAdmissionPolicy (`cicdRunAdmission.gateLedgerActions`, default `[Deny]`): glidepath-api may only patch the ledger keys of an existing release record; new value `api.gateVerdict.serviceAccounts` (default `[pipeline-runner]`).
- Catalog: `promotion.gateLedger.writer` (`direct` default: unchanged; `api`: `promotion-ready` calls the route, never patches a ConfigMap, reads the other gates from the answer, and when the API does not answer after a bounded retry decides from the check runs alone and exits 1 so it shows). Switch to `api` once the glidepath-api image with the route is live; W-8 step 6 follows.
- Tests: `glidepath/api/internal/gateverdict`, `internal/server/gateverdict_test.go`, `record_policies_test.py` (gate-ledger-writes), `pipeline_least_privilege_test.py`, `promotion_fan_in_test.sh` (api scenarios).

### Pipeline trust T4, step 3: the writer, Clearance-token and test tasks run as their own accounts

- Every run the platform starts now names the per-task account in `taskRunSpecs`: `open-release-pr`, `mark-release-merged`, `itsm-*` as `release-record-writer`; `clearance-gate` (fetch, register, render-check), `agent-gates`, `agent-definitions` and `agent-release` as `clearance-gate`; `run-testworkflow` as `test-runner`. Trigger templates and the onboarding templates (resynced into each app's `.tekton/`) both carry it; the onboarding task fills in the task names the catalog renders (`task_names`). New chart value `itsm.enabled` (default `false`) for the two Triggers that start the itsm close tasks. `pipeline-runner` keeps every right until step 6.
- The Clearance join moved to the `join-release` finally task of `clearance-gate-check` (fed by a new `joins` result of the clearance-gate Task, which no longer writes the release record). The gate-ledger write of `comment-pr-check-result` stays: Tekton cannot order finally tasks (see docs/admin/security.md, "Task mapping").

### ref guard: an Off-here rerun names its real ref (I-11)

- With `refProtection.mode: off`, a rerun or chained run (no Pipelines-as-Code annotations) recorded "the commits of unknown" in `ref-protection-summary`. It now names the run's `glidepath.io/origin-ref`, or says it is a platform-created run when none is stamped. Cosmetic: the verdict and result are unchanged. Test: `charts/glidepath-catalog/tests/ref_protection_pipelines_test.py`.

### Pipeline trust T4 step 5: `release-record-writes` and `gate-report-writes` (Audit only)

- Two ValidatingAdmissionPolicies for ConfigMaps in `-cicd` namespaces: `pipeline-runner` and `clearance-gate` may not write a release record (`release-tracking-*` or `hangar.io/subcomponent=release-tracking`); `release-record-writer` may touch only release records and may not change `prUrl`, `releaseId`, `image`, `imageDigest`, `gitRevision` or `kind` once set; `clearance-gate` and `pipeline-runner` may write only `gate-report-<run>` owned by that PipelineRun. `cicdRunAdmission.recordWritesActions` and `gateReportActions` default to `[Audit]`: nothing is refused. docs/admin/security.md, "Pipeline identities". Tests: `charts/glidepath-control-plane/tests/record_policies_test.py`.

### stalled-pipeline detector: catch a PaC queue that waits with free slots (R-4)

- Pipelines-as-Code keeps its `concurrency_limit` queue in the watcher's memory; a missed completion leaks a slot and later runs stay `PipelineRunPending` with nothing running (SRVKP-7608). The stalled-pipeline detector now also flags a run that is pending with state `queued`, older than `stalledPipelineDetector.queueStallMinutes` (default 10), while fewer runs of the same Repository (`pipelinesascode.tekton.dev/repository`) are started and unfinished than its `concurrency_limit`. It logs `QUEUE STALL DETECTED` and creates one `QueueStalled` Warning Event per repository, with the repository, queued run, wait and running-against-limit counts and the watcher-restart recovery; it labels the stalled runs `hangar.io/stall-alerted` and changes nothing else. The ClusterRole gains read-only `get`/`list` on `repositories.pipelinesascode.tekton.dev`. docs/admin/stalled-pipeline-detector.md "Queue stalls", pipeline-performance.md. Tests: `charts/glidepath-control-plane/tests/stalled_queue_detector_test.sh`. On merge to `main` hangar-dev renders the CronJob within minutes.

### clearance-gate: a release is proposed by the author of its source, not by the release bot

- A release PR the pipeline opened is registered with Clearance under the author(s) of the app-repo commits it releases (previous release to this
  one) and the weakest provenance of their source PRs, not the pipeline's GitHub App (kind `person`, `not-agent`), which also let the author clear their
  own tier-2 change. Resolved from the release record, accepted only for a PR whose content is what the record says the pipeline wrote; an unresolvable
  source is registered `unknown` (Clearance denies it). `open-release-pr` keeps `imageDigest` and the promoter (`initiator`) on the record. Every author
  rides in `checks.sourceAuthors`; the promoter is in the gate's comment. See docs/admin/clearance-gate.md, "Who proposed a release".

### propose-merge-check no longer runs for the deploy write-back

- The app-repo audit `push-propose-merge-check.yaml` started on every push to main, including the pipeline's own deploy commits ("Deploy <app> to <env>: <image>"), which change only `glidepath/envs/<env>.release.yaml` and are never PR merges: a PipelineRun and pod per deploy per environment. It now does not start when every changed file, in every commit of the push, is such a release file, the push carries no `Hangar-Merge:` trailer and its tip is not a PR merge. `glidepath/`, `cicd.yaml` and `.tekton/` changes still start it. Checked with cel-go (`hack/ci/build-exemption-cel`, 21 payloads; a push of 20 or more commits, GitHub's cap, is never skipped, and the trailer is read from the head commit too). Existing app repos get it with their next onboarding resync PR. docs/admin/contract.md "propose".

### Release record: written the moment the PR exists, and it survives what comes after

- `open-release-pr` created the change request, pushed the branch and opened the PR, and only then called the change tool again and wrote the release record. 2026-11-16 (backstage 1.0.2 to prod) the change tool's link call failed during a cluster overload, the step exited 1 and no record was ever written; the PR merged and deployed with no Tower row, release log entry, lineage or lead time. Now the record is the first network call after the PR is created. The change link, closing stale proposals and linking a reissue come after it; the link is retried with backoff and, if it still fails, the failure is written on the record (`postPrError`, read by nothing) and logged, and the step succeeds (the itsm gate never reads that note). A re-run finds the open PR and finishes the job (record written or completed, the change id read from the PR's marker, no second PR or change; a record the relay moved on keeps its state). A PR call whose answer was lost adopts the PR it created. The branch's PRs are looked up in every state: a re-run whose branch's PR is already merged and is this release (default base, this cluster/environment, this image tag, still the environment's current tag) is refused, changing nothing, instead of opening a second PR and change. A re-run completes the record under the chain id named by the PR's commit (a rerun can mint a new one), accepted only as a lowercase uuid for this cluster/environment whose record, if any, is this app's and fails the run otherwise; it never blanks a field with an empty value, retries the change link until the record notes it (`changeLinkedAt`), and a link that cannot be made is also posted as one PR comment (a fixed sentence and a reason class, once per class set). docs/admin/release-state.md, tests/release_record_survives_test.py. On merge to `main` hangar-dev renders the Task within minutes.

### cicd-run-shape: a re-run of a push's check is a push to the same branch

- `cicd-run-shape` decided a push by the full ref only (`refs/heads/main`, `refs/tags/vX.Y.Z`). Pipelines-as-Code v0.52.0 records the other spelling when a check of a push is re-run from the git host (check_run / check_suite `rerequested`): `event-type: push` with `source-branch` = the check suite's `head_branch`, the bare name (`main`; observed on `bypass-check-42rhw`, `app-parachute-cicd`, the gitops repos' break-glass audit and release "merged" signal). Under `[Deny]` that run would be refused. A push is now also admitted when `source-branch` equals a `protectedBranches` entry exactly. A push to any other branch, in either spelling, a tag spelled bare, and every non-push event not aimed at a protected branch stay refused. Tests: the event shapes PaC records at runtime for every delivered template. docs/admin/security.md "What a .tekton file may start". On merge to `main` hangar-dev (Argo CD auto-sync, binding still `[Warn, Audit]`) renders the changed expression; nothing starts being refused, the warning count for this shape stops rising.

### Reissue a release PR that was closed unmerged

- `POST /v1/apps/{app}/releases/{chainId}/reissue` starts the app's `promote-release` run for a closed release's own image and commit; `open-release-pr` opens a fresh PR as a new release linked by `reissueOf`/`reissuedBy` (the old record ends `closed`). `GET /v1/apps/{app}/releases/reissuable` lists candidates. Refused unless the record is `proposed`/`closed`, its PR closed unmerged, it was not already reissued (`reissuedBy`), its image repository (exact) and tag match what the source environment's release file carries (the first environment: its own gitops release file, never other records), no newer release or open PR exists (checked again at PR time by `open-release-pr`, which then fails without changing anything), and the commit resolves. The old record is linked with a `resourceVersion`-preconditioned patch; `close_stale_proposals` never closes a release newer than the reissued one. docs/admin/api.md "Reissue a release PR", release-state.md, security.md.

### Promotion lineage: a promotion links back to the flow that built its image

- glidepath-api resolves the build of the image a promote or rollback releases, server-side, from the build's own run (on the cluster, else Tekton Results), bound to the image repository and the commit being
  released, and stamps `glidepath.io/origin-chain-id`, `-chain-slug`, `-trace-id` (and `-traceparent`, `-finished-at`) on the run. The promotion keeps its own chain. Unresolved or ambiguous is
  "origin unknown" and the promotion goes ahead. The release record gets `originChainId`, `originChainSlug`, `originTraceId`; the release read models return `origin`; `GET /v1/apps/{app}/releases?fromChain=` lists
  what came from a build. `stage-preflight` joins the build's trace when the build finished within `promotionLineage.traceJoinWindow` (default 12h, under Tempo's 24h retention) (only a promotion carrying validated origin annotations joins a trace; every other run of the task behaves as before). The lookup has a 5 s deadline and reads at most 20 archived builds; every stamped value is held to one table of shapes shared with the apron admission policy. docs/admin/api.md "Promotion lineage", docs/admin/tracing.md.

### Onboarding resync: "nothing to deliver" is read from the tree

- `deliver-onboarding-files` decided with `git status --porcelain | grep -q .` under `pipefail`: an early `grep` exit gives git SIGPIPE (141), the pipeline reads as failed and the
  `else` ("already up to date") ran for a gitops repository eleven files behind (lab, gate-api, twice; no resync PR, so no release check could start). Both halves now capture the status
  and test the value, log the number of files that differ (or were compared), and a failing `git` stops the step. The same pipe-into-`grep -q` is gone from the agent-login checks
  (`detect-bypass-merge`, `detect-propose-merge`, `cicd-validate`, `clearance-gate`, `agent-gates`, `agent-release`), the two `jq -e` reads of an API reply now fetch first, and two operator scripts under `hack/`.
  `tests/onboarding_resync_decision_test.sh` runs the rendered step against a local origin; `tests/pipefail_early_exit_test.py` fails on a new unannotated `| grep -q` (annotate `# pipe-ok: <reason>`).
  The upgrade note in docs/admin/security.md now says how to trigger a resync and what a repository that has not resynced shows.

### Pipeline trust T3b: ref protection rests on review evidence, not on bypass lists

- `GET /v1/apps/{app}/ref-protection` (API 0.13.0): `protected` now means every commit being released (the commits after the newest release the app's gitops repository corroborates, up to
  the released commit; a first release is the commit alone; at most 250) belongs to a pull request merged into the protected branch of the source repository
  and that pull request has an approving review on its final head, not dismissed, from someone who may push to the repository (GraphQL authorCanPushToRepository) who is not a bot, not its opener and not an author or committer
  of its commits; a merge commit that is not the approved head must be GitHub's (web-flow, verified), and a rebase-merged pull request counts only if what landed equals the reviewed head file by file (a rebase over a base that touched the same file is refused). The start of the range comes from merged release pull requests in the
  gitops repository for the run's own environment and cluster (identified by what was merged, never by title), never from the release-tracking ConfigMaps (the pipeline's account can write them); `api.pipelineLogins` must name the account that opens them. Verdicts `protected`, `unreviewed` (the commits are listed), `unverifiable`; `unprotected` and `unavailable` are gone. The answer carries
  `evidence` (commits, pull requests, openers, mergers, approvers: what the Clearance gate's proposer needs) and the ruleset and branch protection reads as an
  informational `configuration` that never decides. Read-only token only; no override yet (`evidence.accepted` is the empty place for an owner-declared baseline).
- **Removed:** `githubRead.refProtectionPermissions` and `githubRead.refProtectionCallers` (the control plane chart), and the broker's elevated `ref-protection` purpose:
  `/github-read-token` mints only contents, pull requests and metadata read. The platform's GitHub App is not asked for Administration. Values that still set them are ignored.
- **Upgrade: with `refProtection.mode: required`, a release whose commits were not each approved by someone other than their author is refused. A repository with a
  single maintainer cannot pass: set `off` (recorded) or add a reviewer.** A cluster on `off` (the lab) sees no change in behaviour: the guard asks nothing, the record still says
  "Off here". New control plane value `api.pipelineLogins` (pipeline accounts whose approval never counts). docs/admin/security.md "Ref protection".
- `hack/ci/vap-compile`: the package comment names the real flag `-minor`, and a truncated report line is printed instead of dropped.
- Guard and gate tasks unset the GitHub token variables in the step that fetches with it; three repository-name parses no longer cut a name at a dot (`app.example`).

### Fix: the control plane's admission policy `cicd-run-shape` compiles under the API server

- `cicd-run-shape` was refused by the Kubernetes API server (the Argo CD Application could not sync, and the policy was never created): the `catalog` variable was a
  CEL map literal with values of different shapes, and the tag pattern was an ordinary string holding `\.`. The catalog is now three one-shape values (Pipeline to
  parameter names, the push-only names, the any-branch names) and the pattern a raw string. Behaviour is unchanged.
- New CI check `hack/ci/vap-compile` (job `vap-compile`): a Go program that compiles every rendered `ValidatingAdmissionPolicy` with the API server's own CEL compiler,
  for the default values and for `tests/values.vap-full.yaml` (every optional list). The cel-python behaviour tests stay.

### Pipeline trust T3: verified ref protection

- Runs glidepath-api starts are verified from a stamped origin: a rerun copies the origin of the run it repeats (and no other annotation), promote and
  rollback stamp the release's commit and the configured protected branch (a rollback to an older commit of that branch passes by design). The cluster policy
  `glidepath-api-pipelinerun-shape` must allow the `glidepath.io/origin-*` annotations. The broker's elevated ref-protection token is bound to
  `githubRead.refProtectionCallers`, one source repository per token, never a gitops repository; docs/admin/security.md states the blast radius and recommends not setting it.

- Review settings count: a protected branch needs approvals AND `dismiss_stale_reviews_on_push` or `require_last_push_approval`. Chained stages verify the
  origin ref and sha the Trigger stamps on them (`glidepath.io/origin-*`; admission refuses those annotations from a `.tekton` file); a chained run with no
  origin is refused, so drain in-flight chains. `required` needs the platform's GitHub App to hold Administration: write (GitHub shows a ruleset's bypass
  list only to a token with write access to it) and `githubRead.refProtectionPermissions: {administration: write}` (broker, ref-protection call only);
  without that, set `off`. Upgrade order: glidepath-api, glidepath-app, catalog.

- glidepath-api 0.12.0: `GET /v1/apps/{app}/ref-protection?repo=&ref=&sha=` answers whether the git host protects a pushed ref (rulesets or classic
  branch protection requiring a reviewed pull request, blocking force pushes and deletion, with no push-rights bypass; tag rulesets
  restricting creation, update and deletion, and the tagged commit on a protected branch). Verdicts `protected`, `unprotected`,
  `unavailable` (the host's plan), `unverifiable`; a host failure is 502. Read per request, never cached. New env `PROTECTED_BRANCHES`,
  `TAG_REF_PATTERN` (from `cicdRunAdmission`); `glidepath-app` lets `pipeline-runner` `get` the `refprotection` resource.
- glidepath-catalog: new task `verify-ref-protection`, the first task of `release`, `deploy`, `test`, `gitops-image-bump` and `build`; every other task runs after
  it. It reads the run's Pipelines-as-Code annotations, not a parameter, and refuses the run unless the verdict is `protected`.
  **Upgrade: `refProtection.mode` defaults to `required`. A cluster on a host plan without rulesets (the lab's GitHub Free) must set
  `refProtection.mode: off` in its values before taking this release, or every push build and privileged run is refused.** `off` records
  "ref protection: Off here" in the task result and in the release record (`refProtection`). Release the control plane (glidepath-api) before the
  catalog: a required check with no endpoint to ask refuses. docs/admin/security.md, "Ref protection".

### Pipeline trust, slice T2: charts the repository chooses are rendered where there is no token

- New Task `render-manifests`, run as `source-runner` (no Role, no token, no Secret, no projected token), renders the environments of
  `policy-validation-check` and `clearance-gate-check` with the same `helm template` arguments as before (so the objects and Clearance's
  tree digest are unchanged), with no plugin or post-renderer, a CPU-time and file-size limit (`renderManifests` values) and #249's
  symlink refusal. `policy-validation-gate` and `clearance-gate` no longer run helm: each runs twice in its Pipeline (phase `fetch`, then
  phase `decide`) around the render, on one per-run volume, and read the output as data: files opened without following links,
  digests recomputed from a `MANIFEST`, a bounded YAML parse (no tags, no recursive anchor, depth, document and alias-expansion limits).
  Findings shown in a PR comment are escaped and cut.
- A token is never in a URL or an argument any more (`git_auth`: a header scoped to `gitHost`); `with_retry` prints a label; log excerpts posted to PRs, Slack and Backstage are redacted. Names from repository paths and chart sources are validated before use, and no repository string enters a `yq`/`jq` program. `values-check` renders token-less too. Workspace claims in a `.tekton` file are restricted.
- Admission: `render` is in `cicdRunAdmission.sourceTasks` for the three gate Pipelines. The two gitops-repo check templates gain a `gate` workspace
  and `taskRunSpecs` for `render`.
- **Upgrade:** release the three charts together, resync every gitops repository's `.tekton/` (until then its two checks fail, they do not
  pass), check the volume is writable by `source-runner`. A chart with remote dependencies must carry its `charts/` (as before).
  docs/admin/security.md, "Rendering is not done where the credentials are" and its upgrade note.

### Pipeline trust, slice T1: the image build and the registry push credential are separate pods

- `build-image` (runs the `Containerfile` `RUN` lines, as `source-runner`) no longer mounts the registry push credential and pushes
  nothing: it builds an OCI layout into the workspace. New Task `push-image` (a separate pod, new `image-pusher` ServiceAccount: no
  Role, no token) validates that layout (no symlinks or traversal, digests and sizes checked, media types and platforms on an
  allowlist) and pushes it with `oras cp --from-oci-layout` to the repository the run's `image-repo` names. The image digest and
  reference every later task uses (scan, SBOM, API-spec attestation, the Pipeline's `IMAGE_URL`/`IMAGE_DIGEST`) now come from
  `push-image`; `build-image`'s only result is `version`, which `push-image` checks as a tag.
- A pull request's build imports the main BuildKit cache and exports none; a main build exports its cache to the workspace and
  `push-image` publishes it. New optional read-only pull credential for private base images and caches: catalog
  `buildPullCredential.secretName`, control-plane `buildPullCredential.remoteKey` (the push credential is refused for both).
- Admission: `image-pusher` only on `push-image` of the `build` Pipeline (`cicdRunAdmission.pusherTasks`), required by
  `cicd-run-source-isolation`; a build that a push did not start must pass `pr-tag-only=true`, which needs the `-pr` repository.
- `push-image` hardening: exact-key allowlists and duplicate-key detection for every JSON document it interprets (a `Layers` next to `layers` refuses), symlink checks on the whole path, whole-string name matching, a main tag that already exists is never overwritten (a rerun reuses the published image, reports its digest, and attests no build of it), `image-pinned-ref` (`repo@digest`) for every later task, and a main cache that fails validation is skipped with a warning instead of failing the task.
- **Upgrade:** release the three charts together, resync every app's `.tekton/`, supply the pull credential where bases are private, raise
  `build.sourceVolume.size` for large images (the workspace now holds the image and cache layouts). docs/admin/security.md,
  "Image build and push" and the upgrade note.


### Pipeline least privilege: the repository's code runs with no Kubernetes credential

- New `source-runner` ServiceAccount (no Role, no token): `build-source`, `unit-test` and the two artifact builds, the tasks that run
  `build.sh`, `test.sh` and the dependency installs, run as it (`taskRunSpecs` in the generated `.tekton/` build run).
- New `pipeline-trigger` ServiceAccount, the only one that may create PipelineRuns (the Triggers, impersonated by the broker, and
  the onboarding bootstrap Job). `pipeline-runner` can no longer create `pipelineruns` or `taskruns`; the role
  `allow-broker-impersonate-pipeline-runner` is now `allow-broker-impersonate-pipeline-trigger`.
- glidepath-control-plane: admission policies `cicd-run-shape` and `cicd-run-source-isolation` for runs Pipelines-as-Code creates
  from a `.tekton/` file (values `cicdRunAdmission`). **Upgrade order and what is not covered yet: docs/admin/security.md,
  "Pipeline identities".** `glidepath-app` and `glidepath-catalog` release together; resync every app's `.tekton/` before
  setting `sourceIsolationActions` to `[Deny]`.
- `./integration-test.sh` (the test fallback) moves out of `run-testworkflow` into its own Task `run-integration-script`, run as
  `source-runner`; `run-testworkflow` reports `fallback-needed` and, for that case, `outcome: delegated`.
- The admission policy allows only the Pipelines the platform starts from a `.tekton` file, with their parameters validated and tied
  to what Pipelines-as-Code recorded; deploy/test/release start only from a push to `cicdRunAdmission.protectedBranches` or a tag.
- `build-image` runs as `source-runner` too (its Containerfile `RUN` lines are the repository's code): no Kubernetes token in that pod.
- `build-artifact`'s publish step pushes only a regular file inside its output directory (no symlink, no `..`);
  `attest-api-spec` refuses a spec path that is a symlink, behind one, or climbs out; `sast-scan` scans a copy without `.git` or
  symlinks.
- Admission: tags are decided on the full ref (a branch named `refs/tags/v1.0.0` is not a tag); `image-repo` must be the app's own
  repository; `onboarding-resync` may target only `gitops-<app>` under the repository's owner, from a push; accounts per task per
  Pipeline. A repository TestWorkflow is checked before it is applied; `helm template` in the gates refuses symlinks out of the chart and
  no longer prints helm's error.
- Clearance follow-up (not in this release): trust `app-*-cicd/clearance-gate`, then run the gate as it, then drop
  `app-*-cicd/pipeline-runner`.

### A-11: the `propose` scope class (contract version 2)

- App repos get the post-merge audit too: onboarding delivers `.tekton/push-propose-merge-check.yaml` (Pipeline `propose-merge-check`, Task
  `detect-propose-merge`): a PR marked for a person (`Hangar-Merge: person`, or Clearance's "needs a person" check) merged by a bot,
  an agents' login, a non-User account or no named merger is alerted to Slack. Quiet otherwise; never fails the run.

- `agentScope` gains **`propose`**: an agent may add or change a Flight environment, the release step into it and a new
  environment's `cluster` and `production`, but only in a pull request a person must merge. Rules may set `proposeOn`
  (`added`, `changed`, `removed`): any other kind of change to the field is `human`, so a new environment's cluster is
  propose and an existing one's still is not. Secrets, signers, the gates, `deploy.target`, `deploy.chart`, the cloud blocks,
  `api`, `gitopsRepo` and `manifestPath` stay `human`. Docs: contract.md, "propose".
- `tools/cicd_scope.py`: `needs_person(base, head, scope)` lists what is propose; `scope_problems` no longer refuses a Flight
  environment added or changed (GP-SCOPE-003 is now removing one, or any tier change). `glidepath validate`, the validator
  sidecar and `POST /v1/apps/{app}/cicd/validations` answer `needsPerson` (always present); `changes[].agentScope` can read
  `propose`. The `cicd-validate-` check passes such a change and says "needs a person to merge".
- **`contractVersion` is 2.** Roll out Clearance, then Autopilot (its bundle names version 2), then this.
- Catalog: a Clearance `agent-scope` check that is neutral and titled `needs a person: ...` is not success to any reader
  (neutralOkJq), so it holds a release until Clearance posts success (a person merged) or failure (a bot did).
  `detect-bypass-merge` reads it as success only when the PR's merger is a person (account type User, not a `[bot]` login, not in
  `agentGates.agentLogins`), and reports a bypass otherwise.

### C-7: the agent gates move to Clearance's GitHub App (opt-in per cluster)

- New catalog values `agentGates.clearanceChecks` (default `false`) and `agentGates.clearanceAppId`. With
  `agentGates.clearanceUrl` set and `clearanceChecks: true`, the release guardrail reads the Clearance GitHub App's check
  runs `Clearance / agent-identity` and `Clearance / agent-scope` instead of Glidepath's `agent-gates-` check. The
  registry has two new entries (`agent-identity`, `agent-scope`, class integrity, required) and every consumer (the
  ruleset scripts, the promotion fan-in, PROM-03, the guardrail wait, `detect-bypass-merge`, the release log and the
  release PR's governance table) matches them by their exact names. A neutral conclusion (Clearance's `unattested`) counts
  as passing.
- Registry entries may now carry `check` (the exact check-run name another App posts), `integration` and
  `clearanceChecks` (present only when the Clearance checks are on, or off).
- Onboarding stops delivering `.tekton/pull-request-agent-gates.yaml` to app and gitops repos when the switch is on, and
  removes the copy it delivered earlier (the resync PR deletes it).
- The fan-in waits up to two minutes for a check another App reports, which has no finally task to ask again when it lands.
- Without Clearance (empty `clearanceUrl`), or with `clearanceChecks` off, nothing changes: `agent-gates-` stays the
  guardrail and still fails PRs that look like an agent's.
- `hack/apply-guardrail-ruleset.sh` and `hack/apply-agent-gates-ruleset.sh` build the Clearance checks under the App's id
  (`-f <values>`, `--clearance-app-id`) and refuse without it.
- Migration steps and the rollout order: docs/admin/agent-gates.md, "Migration".
