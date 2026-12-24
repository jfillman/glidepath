# glidepath-api

`glidepath-api` answers questions about an app's CI/CD for people, Tower and agents: its runs,
their logs, why a run failed, its release records, the supply-chain evidence on its images, its test
runs, and Glidepath's [contract](contract.md); it can [re-run and cancel](#writes) an app's
PipelineRuns; and it can [propose a promotion or a rollback](#promote-and-roll-back) of a Flight environment.
Phases 1 and 2 of the [Glidepath API spec](https://hangarplatform.dev/library/glidepath-api/) are the reads
(tier T0). Phase 3's first writes (tier T1) are re-run and cancel; a `cicd.yaml` change is
[validated](#validate-a-cicdyaml-change) here before anyone opens the pull request (API 0.7.0), and an app's
[previews](#previews) are read here (API 0.10.0); starting one stays the PR's `preview` label. Phase 4 (tier T2, propose) is promote and roll back: each only starts the app's own `release`
Pipeline, whose gitops PR a human merges. Nothing else is written. Phase 5 starts with the [event stream](#events):
every CDEvent the shared broker carries, re-verified and served as server-sent events with resume. Phase 6b adds the
[live reads](#live-and-archived-reads) Tower's views of runs in flight need, so Tower no longer reads Tekton or pod
logs through its own Kubernetes proxy, and the fleet's run history across every namespace, and (API 0.6.0) the
fleet's [release records and release Events](#the-fleets-release-records) for Tower's Ops Wall and drift view.

**Since phase 6 (2026-10-30) this API is Tower's only CI/CD path.** Tower's backend asks it for every run, log,
app release record, piece of evidence and test run, and sends every re-run, cancel, Flight promote and rollback
through it, for apps and InfraServices alike. There is no fallback: an API error or timeout goes back to the person
(a 4xx keeps its status, anything else is a 502). Tower no longer reads Tekton Results, Testkube or Rekor itself,
verifies no signatures of its own, and its identities can't create or patch a PipelineRun (the cluster refuses it,
[below](#who-may-write)). The Ops Wall's fleet release records and release Events, the last reads Tower made through
its Kubernetes proxy, are served from API 0.6.0 (`GET /v1/releases`, `GET /v1/releases/events`); until Tower's
side ships, Tower still reads the `release-tracking` ConfigMaps and Events itself.

**Not offered, by design:** promoting to a Ground environment and cloud pins. Both are a commit to a repo
(Tower's Ground promote commits straight to the app repo's release file; a pin opens a PR itself), so both
need a GitHub write identity, and the API holds none. They stay in Tower.

The operations are [`api/openapi.yaml`](../../api/openapi.yaml). The contract lists every
operation with its tier, and [`tools/test_glidepath_validate.py`](../../tools/test_glidepath_validate.py)
fails if the server's routes and the spec ever differ.

| Call | Tier | Needs | Returns |
|---|---|---|---|
| `GET /v1/whoami` | T0 | a token | Who the API thinks you are |
| `GET /v1/contract` | T0 | a token | `contract/glidepath-contract.json` |
| `GET /v1/apps/{app}/runs?sinceHours=&limit=&view=` | T0 | `list runs` | Runs newest first; `view=full` adds each PipelineRun and TaskRuns |
| `GET /v1/apps/{app}/runs/{result}` | T0 | `get runs` | One run (the id is the PipelineRun's uid) |
| `GET /v1/apps/{app}/runs/{result}/logs/{taskRun}` | T0 | `get runs/logs` | One TaskRun's step logs, as text |
| `GET /v1/apps/{app}/runs/{result}/explain` | T0 | `get runs/logs` | Each failed TaskRun's failing step, its [known failure](#explain) id, hint and field, and the line that matched |
| `GET /v1/apps/{app}/live` | T0 | `list runs` | Every [live](#live-and-archived-reads) PipelineRun and TaskRun in the app's namespace, as the cluster lists them |
| `GET /v1/apps/{app}/live/taskruns/{taskRun}/logs/{container}` | T0 | `get runs/logs` | One container's log from a live TaskRun's pod, with timestamps, as text |
| `GET /v1/runs?app=&sinceHours=&limit=` | T0 | `list runs` (cluster-wide without `app=`) | Finished runs across every namespace, newest first, each with `namespace` and `app` |
| `GET /v1/live?app=` | T0 | `list runs` (cluster-wide without `app=`) | Every live PipelineRun in the cluster |
| `GET /v1/live/taskruns?app=&pipelineRuns=` | T0 | `list runs` (cluster-wide without `app=`) | The live TaskRuns of the named PipelineRuns |
| `GET /v1/releases?app=` | T0 | `list releases` (cluster-wide without `app=`) | Every [release record](#the-fleets-release-records) in the cluster, each with `namespace` and `labels` |
| `GET /v1/releases/events?app=` | T0 | `list releases` (cluster-wide without `app=`) | The `ReleaseStalled` and `ReleaseDrift` Events about release records |
| `GET /v1/apps/{app}/releases` | T0 | `list releases` | Every `release-tracking-*` record of the app |
| `GET /v1/apps/{app}/releases/{chainId}` | T0 | `get releases` | One record; `clearance: {id, tree}` joins it to its Clearance change (below) |
| `GET /v1/apps/{app}/evidence?image=` | T0 | `get evidence` | Every signature and attestation on the image, each [re-verified](#evidence) |
| `GET /v1/apps/{app}/tests?limit=` | T0 | `list tests` | The app's [test runs](#tests) from Testkube, newest first |
| `GET /v1/apps/{app}/tests/{id}/report` | T0 | `get tests` | A run's JUnit report, as XML |
| `POST /v1/apps/{app}/pipelineruns/{name}/rerun` | T1 | `rerun runs` | [Re-run](#re-run) a PipelineRun, once per `Idempotency-Key` |
| `POST /v1/apps/{app}/pipelineruns/{name}/cancel` | T1 | `cancel runs` | [Cancel](#cancel) a PipelineRun, or say it already finished |
| `GET /v1/apps/{app}/environments` | T0 | `list environments` | The app's [release plan](#release-plan): environments, tiers, promotion order |
| `GET /v1/apps/{app}/environments/{env}/rollback-plan?cluster=` | T0 | `get environments` | The environment's current release and its eligible [rollback targets](#rollback-plan) |
| `POST /v1/apps/{app}/environments/{env}/promote` | T2 | `promote environments` | [Promote](#promote) to a Flight environment: start the release run, once per `Idempotency-Key` |
| `POST /v1/apps/{app}/environments/{env}/rollback` | T2 | `rollback environments` | [Roll back](#roll-back) a Flight environment to a plan target, once per `Idempotency-Key` |
| `GET /v1/events?app=&type=&since=` | T0 | `list events` | The [CDEvents stream](#events), as server-sent events, resumable with `Last-Event-ID` |
| `GET /v1/events/recent?app=&type=&since=&limit=` | T0 | `list events` | The same events from the buffer, as JSON |
| `POST /v1/apps/{app}/pulls/{n}/classification?head=&dryRun=` | T0 | `create classifications` | The [change kind](#change-classification) of gitops pull request `n` at `head`, computed on the first ask and stored write-once |
| `GET /v1/apps/{app}/pulls/{n}/classification?head=` | T0 | `get classifications` | The stored [change kind](#change-classification) of that head; 404 until a POST stored it |

Runs come from Tekton Results, so they cover 30 days and never go back past the creation of the
app's current `-cicd` namespace (an app deleted and recreated under the same name doesn't inherit
the old one's runs). The shapes are what Tower's backend served itself (runs since 2026-10-08, evidence
and tests since 2026-10-28), so Tower's views take these answers unchanged; until phase 6 (2026-10-30) Tower
compared its own answers against these field for field.

## Where it runs

`charts/glidepath-control-plane/templates/api/glidepath-api.yaml`: two replicas in
`platform-system` on the control-plane cluster, Service `glidepath-api:8080`. It renders nothing
until `apiImage` is set; `api-ci.yaml` builds a multi-arch image on every merge to main that
touches the API or the contract and sets `apiImage` to its `sha-` tag plus its digest
(`sha-<short>@sha256:<digest>`, so the values fix the image bytes), the same loop the broker images use. The contract is baked into the image, so `GET /v1/contract` always matches the code.

**A red `api-ci` run on a push to main means no image.** The `image` job needs the `test` job, so when tests
fail on main no image is built, `apiImage` is not bumped, and the lab keeps running the previous
glidepath-api image with nothing else signalling it. The failed run's job summary says so. To see which image is
live: `kubectl -n platform-system get deploy glidepath-api -o jsonpath='{.spec.template.spec.containers[0].image}'`
(the `sha-` tag is the commit it was built from); compare it with `apiImage` in
`charts/glidepath-control-plane/values.yaml` on main. Fix the failure on main (or re-run the workflow if the
test was a flake) to get the image built.

Tekton Results is read through `tekton-results-relay`, the hop Tower used itself until phase 6 (2026-10-30). The
relay holds the Results read grant; the API decides who may ask before it asks.

Each replica caches what it reads in memory (nothing persisted; Results stays the record). A
finished run never changes, so it is kept 7 days; run lists for a minute, step logs for an hour. A
cold `view=full` read of a busy app's window is several MB from Results and can take longer than a
caller waits (Tower gives up at 10 s), so a cache-filling read is detached from the request: it
finishes within 90 s and fills the cache even when its caller has gone, and concurrent callers
asking for the same thing share one read. At start-up each replica reads every app's last 7 days of runs in the
background, one app at a time (`cmd/glidepath-api/warm.go`; it needs `list` on namespaces to find them), so its first
answers after a restart or a deploy are cached ones.

A cached run is kept as its JSON, not as decoded objects, and a list of runs is served from that JSON as it is; only a
caller that reads the fields (`explain`) decodes one. Decoded, 7 days of every app was about 150 MB of heap on the dev
cluster on 2026-11-01, and a cold read of backstage's 30 days (Tower's Releases view asks for 720 hours) on top of it
OOM-killed both replicas at their old 256 Mi limit: Tower showed `Archived runs unavailable: ... 502`. The container's
memory is `api.resources` (limit 512 Mi) with `api.goMemLimit` (`GOMEMLIMIT`, 400 MiB), so the Go GC works harder as
the cache fills instead of the kernel killing the pod.

## Calling it

In the cluster, send a ServiceAccount token:

```shell
curl -H "Authorization: Bearer $(cat /var/run/secrets/kubernetes.io/serviceaccount/token)" \
  http://glidepath-api.platform-system.svc.cluster.local:8080/v1/apps/boarding-api/runs
```

From outside, go through the API server's service proxy. The API server authenticates you and then
drops `Authorization` before forwarding (a Kubernetes limit, the one `tekton-results-relay` exists
for), so send the token again in `X-Glidepath-Authorization`:

```shell
TOKEN=$(kubectl create token <sa> -n <ns>)
APISERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
curl --cacert <the cluster's CA file> -H "Authorization: Bearer $TOKEN" -H "X-Glidepath-Authorization: Bearer $TOKEN" \
  "$APISERVER/api/v1/namespaces/platform-system/services/glidepath-api:8080/proxy/v1/whoami"
```

The caller needs `services/proxy` on `glidepath-api` for that path, and the API then checks the
token itself, so the proxy grant alone reads nothing.

### People, over the Gateway route

Where the chart's `api.oidc` and `api.route` are set (API 0.11.0), a person calls glidepath-api directly at
`http://glidepath-api.<domain>` with an ID token from people-dex, the same Dex in front of GitHub that Clearance
trusts. The API server and its proxy are not in the path.

- **Which tokens.** A bearer token whose `iss` is `api.oidc.issuer` is verified by glidepath-api itself: the
  signature against Dex's keys (read in cluster, `api.oidc.jwksUrl`), `iss`, `aud` (glidepath-api's own client id,
  `api.oidc.audience`, so a token minted for Clearance is refused here), and `exp`. Every other token still goes to
  TokenReview, so ServiceAccounts and Tower's federated identities work over the route too.
- **Key URL over https.** `api.oidc.jwksUrl` should be Dex's https key URL. When the cluster CA signs it, set
  `api.oidc.jwksCAConfigMap` to a ConfigMap in the release namespace holding the CA as `ca.crt`: the chart mounts it
  read-only and sets `OIDC_JWKS_CA_FILE`, and glidepath-api adds that PEM to the system roots for the key fetch only.
  An unreadable file, or one with no certificate, stops glidepath-api at start. A plain-http key URL still works but
  logs a warning at start.
- **Who it is.** The person is `people:<GitHub login>` (from `preferred_username`), authorized by the same
  SubjectAccessReview as every caller. What a person may do is RBAC on that user name. With `api.oidc.bindReaders`
  (the default) every allowed person is bound to `glidepath-api-reader`; writes need the name under
  `api.operators.users` or `api.releasers.users`, like any other identity.
- **Who may sign in.** Dex signs in any GitHub user, so only `api.oidc.allowedUsers` get in (`GP-AUTH-005`); the
  chart refuses `api.oidc` without the list. A person is never a delegate and may not send `X-Glidepath-On-Behalf-Of`
  (`GP-AUTH-003`).
- **Getting a token.** Dex's static public client `glidepath-api` (device flow), the way `hangar_login.py` signs in
  to Clearance. ID tokens last an hour; there is no refresh.

```shell
curl -H "Authorization: Bearer $ID_TOKEN" http://glidepath-api.hangar-dev.local/v1/whoami
```

The lab's Gateway listener is plain HTTP, as Clearance's and Dex's routes are: the token crosses the LAN in the
clear. Use it on a trusted network only, or put TLS on the Gateway first.

## Who may read what

**Who you are** is a TokenReview by the cluster, so anything the API server trusts works: an
in-cluster ServiceAccount, or a federated identity from another cluster (Tower's identities from
the prod cluster arrive as `hangar:<cluster>:<serviceaccount>`).

**What you may read** is a SubjectAccessReview in the app's `-cicd` namespace, on a group nothing
serves: `glidepath.hangar.io`, resources `runs`, `runs/logs`, `releases`, `evidence`, `tests`, `environments`,
`events`, `cicd` (verb `validate`), `refprotection` (see [Ref protection](#ref-protection)) and `classifications` (verbs `get`
and `create`, see [Change classification](#change-classification)). RBAC
only needs the strings, so access is ordinary RBAC:

- `api.readers` binds the chart's `glidepath-api-reader` ClusterRole cluster-wide (users, groups,
  ServiceAccounts). Empty by default: a fresh install grants nobody.
- To let one identity read one app, bind the same ClusterRole with a RoleBinding in that app's
  `-cicd` namespace.

An app that doesn't exist answers 403 to a caller who couldn't read it if it did, and 404 only to
one who could, so the API doesn't tell strangers which apps exist.

**On behalf of.** A delegate, such as Tower, may name the person it acts for in
`X-Glidepath-On-Behalf-Of`. Only usernames in `api.delegates` may send it; anyone else gets
`GP-AUTH-003`. Every call, read or write, is authorized as the caller itself; the person is recorded in
the audit line. A delegate's write must name the person ([who may write](#who-may-write)).

## Writes

The T1 writes, both on a live PipelineRun in the app's `-cicd` namespace. The namespace always comes from
the app in the path (the same resolver the reads use), never from the request. They replaced Tower's
own Re-run and Cancel (backstage `packages/backend/src/tektonActions.ts`, removed in phase 6, 2026-10-30) and build
the same objects; Tower's Re-run and Cancel now call them.

### Re-run

`POST /v1/apps/{app}/pipelineruns/{name}/rerun` with an `Idempotency-Key` header. It reads the live
run `name` and creates a copy, exactly as Tower's `rerunBody` did: the same `spec` without
`spec.status` (re-running a cancelled run must not start it cancelled), and only the
`hangar.io/app`/`hangar.io/flow` labels (or the pre-rebrand `platform.io/` pair), so the Pipelines-as-Code
annotations and trigger label are dropped and PaC never reports a commit status for it. Tekton has no
restart; this is `tkn pipelinerun start --use-pipelinerun`.

Two things differ from Tower's body, both for idempotency: the run has a `name` instead of a
`generateName`, and two annotations.

```json
{"metadata": {"name": "ci-0-build-abc-rerun-3f9a1",
  "annotations": {"glidepath.hangar.io/rerun-of": "ci-0-build-abc",
                  "glidepath.hangar.io/idempotency-key-sha256": "3f9a1c..."}}}
```

**Idempotency.** "A re-run creates exactly one PipelineRun" holds across retries and both replicas
with no shared memory: the API server is the lock. The name is `<name>-rerun-` (cut at 58 characters,
as the API server cuts a `generateName` prefix) plus the first 5 hex characters of
`sha256(app + "/" + name + "/" + key)`, so it is as long as the name Tower's `generateName` got. A
second create with the same key fails with AlreadyExists; the API reads the run that holds the name and
answers it as a replay when its annotations say it is the re-run of `name` with this key's full hash,
and `GP-API-409` otherwise (another key that shares the 5 characters, one in a million, or any other
object). A retry after the source was pruned (finished runs go about an hour after completion) still
answers with the run it made. The key is the caller's: 1 to 128 characters of `[A-Za-z0-9._:-]`, the
same on every retry of one re-run and new for the next. A missing or malformed key is `GP-API-400`.

| Answer | Status | Body |
|---|---|---|
| Created | 201 | `{"name": "<new>", "replayed": false}` |
| The same key again | 200 | `{"name": "<new>", "replayed": true}` |
| Name taken by something else | 409 | `GP-API-409` |
| No such run (and no re-run for this key) | 404 | `GP-API-404` |

### Cancel

`POST /v1/apps/{app}/pipelineruns/{name}/cancel` sends the JSON merge patch
`{"spec":{"status":"CancelledRunFinally"}}`, the status Tower's own Cancel sent: the pipeline's `finally`
tasks still run (notify-backstage, notify-slack), so a cancel is announced like a failure. It reads the
run first, and a run that needs nothing is answered, not refused, so a retry is always safe:

| Run | Status | Body |
|---|---|---|
| Running or pending | 200 | `{"name": "...", "status": "cancelled"}` (patched) |
| `spec.status` already `Cancelled` or `CancelledRunFinally`, or its `Succeeded` condition reason is a cancel | 200 | `"status": "already-cancelled"` (not patched) |
| `Succeeded` condition `True` or `False` | 200 | `"status": "already-finished"` (not patched) |
| No such run | 404 | `GP-API-404` |

A run stopping gracefully (`StoppedRunFinally`) is still cancelled. A run that finishes between the
read and the patch answers `cancelled`; Tekton ignores the status on a finished run.

### Dry run

`?dryRun=true` on either does every read and check, then the create or patch as a Kubernetes
server-side dry run (`dryRun: All`): admission runs, including the policy below, and nothing is
stored. The answer is 200 and carries what a real call would write (how Tower compared its own body with the
API's before its writes moved here):

```json
{"name": "ci-0-build-abc-rerun-3f9a1", "replayed": false, "dryRun": true, "object": {"apiVersion": "tekton.dev/v1", "kind": "PipelineRun", "metadata": {...}, "spec": {...}}}
{"name": "ci-0-build-abc", "status": "cancelled", "dryRun": true, "patch": {"spec": {"status": "CancelledRunFinally"}}}
```

A dry run of a key already used answers the replay, with the run it found as `object`. A dry run is
audited with `"dryRun": true`.

Through the API server's service proxy (how Tower calls), ask with the header `X-Glidepath-Dry-Run: true`
instead: the API server refuses a proxied request with `dryRun` in its query ("dryRun is not supported").
Query and header may both be given only if they agree.

### Who may write

**Authorization is a SubjectAccessReview on the caller**, as for reads: `rerun` or `cancel` on
`runs.glidepath.hangar.io` in the app's namespace. The chart's `glidepath-api-operator` ClusterRole holds
both verbs; `api.operators` binds it cluster-wide (users, groups, ServiceAccounts, empty by default), and
a RoleBinding to it in one app's `-cicd` namespace grants that app alone. It holds no read, and read
access alone is `GP-AUTHZ-001` on a write.

**Both identities are on every write.** When the caller is a delegate (Tower), the write must carry
`X-Glidepath-On-Behalf-Of`, or it is refused with `GP-AUTH-004` before anything is read. The person is
**not** authorized by the API: they are a Backstage identity, not a Kubernetes one, so no
SubjectAccessReview can be asked about them. The delegate is trusted to have checked the person, which
Tower does with its owner permission before it calls. The API authorizes the delegate, and records the
person. So `api.operators` should list a delegate only when that delegate does its own per-person
check.

**The cluster's shape lock.** glidepath-api's own ServiceAccount holds `get`, `create` and `patch` on
`tekton.dev` `pipelineruns` cluster-wide (apps are onboarded after install), which RBAC can't narrow to
Glidepath's shape. The admission policy `glidepath-api-pipelinerun-shape` (`tower-pipelinerun-shape` until phase 6,
2026-10-30; gitops `30-policy/kyverno-policies/tower-identity-writes.yaml`, rendered by Apron) holds
`system:serviceaccount:platform-system:glidepath-api` to it: an app's or InfraService's `-cicd` namespace
(`^(app|infra)-[a-z0-9-]+-cicd$`), a cluster-resolver `pipelineRef` into `platform-catalog`, SA `pipeline-runner`, no
inline spec, no `taskRunSpecs` (a rerun of a build run carries the four `source-runner` entries, see [security.md](security.md#upgrade-note) item 5), a hostAliases-only podTemplate, `emptyDir` or `volumeClaimTemplate` workspaces, no
PaC annotations, and an update may only set `spec.status` to `Cancelled`, `CancelledRunFinally` or
`StoppedRunFinally`. It also matches Tower's writer identity (`tower-actor`), only to refuse any PipelineRun write
from it: Tower writes PipelineRuns only through this API. A write the cluster refuses, there or in RBAC, is
`GP-API-422` and is not worth retrying.

## Promote and roll back

Tier T2, propose. Both writes do one thing in the cluster: create the app's `release` PipelineRun from the
TriggerTemplate glidepath-app renders into its `-cicd` namespace (`promote-release` or `rollback-release`), the
run Tower's Promote and Roll back start today. That pipeline's gates run, its `open-release-pr` opens the gitops PR
with the platform's GitHub App and writes the release record, and **a human merges the PR**. The API cannot merge,
push, or open a PR: its GitHub token reads only ([below](#the-github-read-token)). So an agent can propose a
staging promotion and watch the release record reach `healthy` after a person merges it, and has no way to merge
it itself.

They port Tower's (backstage `packages/backend/src/glidepathPromote.ts`, `glidepathReleaseRun.ts`,
`glidepathRollback.ts`, `releasePlan.ts`; Tower's copies were removed in phase 6, 2026-10-30, and its Promote and
Roll back to a Flight environment call these), with three differences: a Ground target is refused, the run's name
comes from the `Idempotency-Key`, and a rollback does not wait for its PR.

### Release plan

`GET /v1/apps/{app}/environments` is Tower's `fetchReleasePlan`: the app's `cicd.yaml` read from GitHub (the
source repo's, or an InfraService's `gitops-infra-<name>`), and the same JSON:

```json
{"order": ["dev", "staging", "prod"], "orderSource": "promotionOrder", "lower": ["dev"],
 "upper": [{"name": "staging", "cluster": "hangar-prod"}, {"name": "prod", "cluster": "hangar-prod", "production": true}]}
```

`order` is `deploy.environments` in order when every entry is Ground or Flight (`promotionOrder`); otherwise the
order of the deploy/release steps of whichever pipeline has the most of them, the first-defined winning a tie
(`pipeline-steps`). `lower` is Ground, `upper` Flight. `releaseFile` appears when `deploy.releaseFile` is set. An
app with no `cicd.yaml` yet gets an empty plan, not an error. A `cicd.yaml` with a duplicate key is refused.

### Rollback plan

`GET /v1/apps/{app}/environments/{env}/rollback-plan?cluster=<cluster>` is Tower's `fetchRollbackPlan`, byte for
byte: from the release records labelled with this app, environment and cluster, `current` is the newest that ran
(states progressing, healthy, aborted, degraded, sync-failed; by `prCreatedAt`), and `targets` the newest five that
reached `healthy` (by `healthyAt`), less records written before ADR-0021 phase 4, the current release, its image,
and repeats of an image, newest first. This is the window the release gates check.

```json
{"current": {"releaseId": "rel-3", "image": "ghcr.io/o/shop:1.2.0-3333333", "state": "healthy", "stateAt": "..."},
 "targets": [{"releaseId": "rel-2", "image": "ghcr.io/o/shop:1.1.0-2222222", "gitRevision": "2222222...",
              "gitUrl": "https://github.com/o/shop", "healthyAt": "...", "state": "superseded"}]}
```

`current` is absent when nothing has run there, and a field the record lacks is absent, as in Tower's.

### Promote

`POST /v1/apps/{app}/environments/{env}/promote` with an `Idempotency-Key` and the body Tower's `/promote` takes,
less what the path says:

```json
{"cluster": "hangar-prod", "sourceEnv": "dev", "sourceCluster": "hangar-dev"}
{"cluster": "hangar-prod", "sourceImageRepo": "ghcr.io/o/shop", "sourceImageTag": "1.0.0-abc1234"}
```

Exactly one source pair, as Tower requires (`GP-API-400` otherwise). Then, in Tower's order:

1. **Order.** The target must be the environment immediately after `sourceEnv` in the release plan (compared
   case-insensitively), or for a first deploy (the image pair) the app's first environment. Anything else is
   `GP-API-422`: one stage at a time.
2. **Flight only.** A Ground target is `GP-API-422`. Tower promotes to Ground with a direct commit to the app repo's
   `glidepath/envs/<env>.release.yaml`, authored as the deploy bot, which needs a GitHub write identity the API does
   not hold.
3. **Source**, resolved server-side exactly as Tower's `resolveSource` does, never from what the client or the
   cluster says is running. A Ground source: `glidepath/envs/<env>.release.yaml`'s `release.image`, then
   `glidepath/envs/<env>.yaml`'s `release.image`, then its `rollout.image`, from the app repo; the commit is the
   tag's trailing sha expanded against the app repo. A Flight source: `<cluster>/<env>/release.yaml` in
   `gitops-<app>`, then `values.yaml`, each `release.image` falling back to `rollout.image`, promoted from
   `release.image.source` (the Ground repository) when the file records one; the commit is
   `releaseTracking.gitRevision` when the file still has one, else the tag's sha. A first deploy uses the client's
   image only once its tag's sha resolves to a real commit of the app repo. Nothing recorded is `GP-API-422`; a
   file with invalid YAML (a duplicate key) is an error naming the file.
4. **Dedupe.** If the PR from `release-<env>-<sha8>` (the branch `open-release-pr` uses) is open in `gitops-<app>`,
   the answer is that PR and nothing starts: `200 {"mode": "pr", "prUrl": "...", "alreadyOpen": true}`.
5. **Start.** The `promote-release` template's PipelineRun with Tower's params (`env`, `cluster`, `git-url`,
   `git-revision`, `image-ref`, `initiator`), created in the app's namespace:
   `201 {"mode": "pipeline", "pipelineRun": "promote-staging-abc1234d-3f9a1c"}`.

`initiator` is the person (`X-Glidepath-On-Behalf-Of`) when a delegate calls, else the caller's username. It lands
in the run's `hangar.io/initiator` annotation and the release PR, as Tower's does.

### Roll back

`POST /v1/apps/{app}/environments/{env}/rollback` with an `Idempotency-Key` and
`{"cluster": "...", "targetReleaseId": "...", "reason": "..."}` (`reason` required, trimmed, at most 1024
characters). Tower's `startRollback`: the rollback plan is computed for the environment and cluster; nothing
released there yet, or a `targetReleaseId` that is not one of its `targets`, is `GP-API-422`. If the PR from
`release-rollback-<env>-<sha8>` is open, the answer is it. Otherwise the `rollback-release` template's PipelineRun
starts with `rollback-of` the current release's id, `rollback-reason`, and `config-revision: main`:

```json
{"alreadyOpen": false, "pipelineRun": "rollback-prod-2222222b-7c01d2", "target": {...}, "replaces": "rel-3"}
```

Tower held its request up to 90 s for the run's PR; the API answers as soon as the run exists, and the PR
appears where Tower's release tracker already follows the run (`GET /release-run` accepts these names).

### Reissue a release PR

`POST /v1/apps/{app}/releases/{chainId}/reissue` with an `Idempotency-Key` and **no body** (one is ignored). A release PR
that was closed without merging is replaced by a fresh one: the app's own `promote-release` template starts the `release`
Pipeline for the closed release's own image and commit, and its `open-release-pr` opens a **new** pull request from the
**current** default branch of the gitops repo (and a new release record). The closed PR is never reopened or pushed to:
the review-evidence code treats a release PR as a baseline only when it has exactly one commit and was never reopened or
force-pushed ([refprotection](security.md#ref-protection)), and a new PR is how that stays true. A human merges the new PR,
as for every release.

Same tier (T2), same verb (`promote` on `environments`, so the `glidepath-api-releaser` role), same caller rules (a delegate
names the person: `GP-AUTH-004`), same audit line and same run shape as promote. Nothing in the request chooses an image,
a commit, an environment, a cluster or a chain: they are the closed release's, read from its release record
(`release-tracking-<chainId>`), and the PR's state is read from the git host through the broker's read-only token.

**Refused with `GP-API-422` and a reason, in this order:**

1. the record is not in state `proposed` or `closed` (a release that merged, ran, was superseded or was rolled back is not
   reissuable; see [the states](release-state.md#reissue));
2. no release PR of this app's gitops repo is recorded, or that PR is still **open**, or it was **merged**;
3. the record is a rollback (start it again from the Deployments tab), has no image (written before ADR-0021 phase 4), or its
   image, commit or source repository are malformed or not this app's (the image's repository is not `<app>`, its sha is not the
   recorded commit, the commit is not a full sha, `gitUrl` is another repository), or the PR was not opened from
   `release-<env>-<sha8>`;
3b. the record already has `reissuedBy` (the first reissue's run may be pruned; the record is what says it happened);
4. the environment is no longer a Flight environment in the app's `cicd.yaml` order;
4b. the **source environment** (the one before it in the release order, read as promote reads it) no longer carries this image
   (staging rolled back since: the reason names the environment and what it carries now), or the record's image **repository**
   (registry and path, exactly) is not the one that environment's release file names. The first environment has no source
   environment: the anchor is its own gitops release file (`<cluster>/<env>/release.yaml` on the default branch, which only a reviewed
   merge changes), never other release records; no file yet, or one naming another repository, is a refusal;
5. a **newer release** of the app to this environment and cluster was opened since, or one was **merged** after this one
   was opened (a reissue never replays an old release over a newer one);
6. **another release PR for the environment is open** (checked per environment name: the git host does not say which cluster a
   PR is for, so this is stricter, never looser);
7. the commit does not resolve in the app repository;
8. the release was already reissued: the run is named from the closed release's chain id
   (`promote-<env>-<sha8>-<6 hex of sha256(app/reissue/env/cluster/chain)>`), so a release is reissued **at most once**; a
   second call with another key is refused and names the first run (re-run it if it failed). The same key replays (`200`,
   `"replayed": true`).

**Known limits.** The source-environment check uses the environment before this one in the release order, so a release that was one
of several environments a single pipeline released to can be refused falsely (it fails closed; promote again). A window of tens of
seconds remains between the PR-time guard and the PR's creation.

**Re-checked at PR time.** Checks 5 and 6 are made when the call arrives, and the run opens its PR minutes later. When the run
carries `reissue-of`, `open-release-pr` repeats them from the cluster and the git host before it creates anything: the reissued
release must still be the newest for the app, environment and cluster, and no other release PR for the environment may be open;
if not, the run fails and changes nothing. A reissue also never closes a release newer than the one it reissues
(`close_stale_proposals` skips it), and marking the old record `closed`/`reissuedBy` is a JSON patch with a `resourceVersion`
precondition, re-read on conflict, so a record the relay has moved to `merged` is never overwritten.

`404` for a release record that does not exist for the app (another app's is not found through this one); `400` for a
malformed chain id or `Idempotency-Key`. `?dryRun=true` does every check and a server-side dry run of the create.

```json
{"mode": "pipeline", "pipelineRun": "promote-prod-abc1234d-bd320d", "reissues": "11111111-2222-4333-8444-555555555555",
 "closedPrUrl": "https://github.com/jfillman/gitops-shop/pull/7", "env": "prod", "cluster": "hangar-prod",
 "image": "ghcr.io/jfillman/shop:1.2.3-abc1234", "linked": true}
```

**A new chain, linked to the old.** The reissue is a new release: a new chain id (the `release` Pipeline's preflight mints it),
a new record and a new PR. The run carries `glidepath.io/reissue-of: <closed chain id>`, stamped by the API from the record it
read and never from a parameter (admission refuses every `glidepath.io/` annotation on a run a `.tekton` file creates);
`open-release-pr` writes it on the new record as `reissueOf` and marks the closed one `reissuedBy` (ending it `closed` if it was
still `proposed`). `GET /v1/apps/{app}/releases/{chainId}` returns both as `reissue: {of, by}`. A cluster whose admission policy
for glidepath-api's runs does not yet list `glidepath.io/reissue-of` is not refused: the run starts without it and the answer says
`"linked": false`.

**What works for which release.** A Tower promotion has a `promote-release` template and its record carries `image`,
`gitRevision`, `gitUrl`, `env` and `cluster`. A release that was **a step of a build flow** (Backstage) writes the same record
keys (`image` is the `IMAGE_REF` the step released, `gitRevision` the flow's commit), and the template's parameters (env, cluster,
git-url, git-revision, image-ref, initiator) express all of it, so it is reissued the same way, as a promotion-shaped run (its own
flow, `hangar.io/flow: promote`). What differs from the original step: the reissue starts its own flow, so `flowStartTime` (the
lead-time anchor) is the reissue's, and the build's `configJson` is read again from `cicd.yaml` at the commit. An app with no
`promote-release` template (not a Kubernetes target) is refused with the template's name, like promote.

`GET /v1/apps/{app}/releases/reissuable` (T0, `list` on `releases`) lists the candidates: for each environment and cluster, the
**newest** record, when it is `proposed` or `closed` and its PR is closed unmerged, with `eligible` and, when not, the `reason`.

### Promotion lineage

A promotion is its own flow: it keeps its own chain id and slug, and its release record is `release-tracking-<its chain>`
(one record per chain, one environment, one PR). What it needs is the link back to the flow that **built** the image.
glidepath-api resolves that **server-side** when it starts a promote or rollback run, and never from the caller (a body
field naming an origin is ignored):

- **Source.** The build's own run: the `build` PipelineRun on the cluster (Tekton deletes a finished run about an hour
  after it ends) or its copy in Tekton Results (the 30-day archive). That run names the image repository it pushed
  (`IMAGE_URL`), the digest (`IMAGE_DIGEST`), the commit it built (`CHAINS-GIT_COMMIT`) and, through its `preflight`
  task, the chain id, slug and trace the flow minted.
- **Binding.** The lookup is for the **image repository and the commit being released**, both of which the API itself
  resolved (from the source environment's release file, or the rollback target's record). A build of another
  repository (a pull request's `-pr` image) or another commit is never a candidate. The caller supplies neither a chain
  id nor a build.
- **Digest.** When the source environment's release file pins a digest (`release.image.digest`, written when
  `promotion.pinDigest` is on), only the build that pushed **that** digest is the origin; a build of the same commit
  that pushed other bytes is not, and no match is "origin unknown". The digest comes from the file, never the body. A
  rollback has no pinned digest to read (the release record keeps the image tag only) and resolves without one.
- **No pinned digest.** Two builds that pushed the SAME digest (a rerun): the earliest finished one, the build that
  produced the content. Two builds with DIFFERENT digests: nothing is resolved, because the tag could be either. A
  source that cannot be read (Results down) also resolves nothing, with the error; a failed read is never answered as
  "no build".
- **Limits.** The whole lookup runs under a deadline (`LINEAGE_TIMEOUT_SECONDS`, default 5): a Results service that does
  not answer in time resolves nothing (`origin unknown: lineage lookup timed out`) and the promotion starts. At most 20
  archived builds of a commit are read (more is a failed read, never a truncation: an unread build could have pushed a
  different digest). The archive is searched through the namespace's **500 most recently finished runs** (every Pipeline,
  newest first, within 30 days): in a busy namespace that finishes more runs than that between the build and the promotion,
  the build is not in the list and the origin is unknown. The build is found on the cluster first, so this only matters for
  builds older than about an hour.
- **Unresolved is not refused.** Lineage is information, not a gate. With no origin the promotion starts as before and
  the answer says `"originUnknown": "origin unknown: <why>"`; the run carries no origin annotations and the record no
  origin fields. A build older than the archive (30 days) and the first promotion of an image built elsewhere are the
  common cases.

The answer of promote and rollback:

```json
{"mode": "pipeline", "pipelineRun": "promote-staging-e65cefae-7ef9ab",
 "origin": {"chainId": "94e8228a-5cdc-4350-914a-d73802e5b296", "chainSlug": "ornate-ram",
            "traceId": "98f0963d6bc08cb69e6051852fc528de", "run": "ci-0-build-nm682"}}
```

The run carries it as annotations the API sets (`glidepath.io/origin-chain-id`, `origin-chain-slug`, `origin-trace-id`,
and for the trace join `origin-traceparent` and `origin-finished-at`). Every value is held to one table of shapes
(`lineage.Shapes`: a UUID, two lowercase words, 32 hex, a W3C traceparent ending `-01`, an RFC 3339 UTC time) that is
identical to the cluster policy's, so a value the API stamps is never one admission refuses; an origin outside the table
is not stamped and the answer says `origin unknown`. Admission refuses every
`glidepath.io/` annotation on a run a `.tekton` file creates (`cicd-run-shape`), so a repository cannot claim another
flow's lineage; the catalog's trusted tasks read them from the run itself, never from a parameter.

- **Release record** (`release-tracking-<chain>`): `originChainId`, `originChainSlug`, `originTraceId`, written by
  `open-release-pr`. `GET /v1/apps/{app}/releases/{chainId}` and the list return them as `origin`
  (`{chainId, chainSlug, traceId}`, absent when there is none; `data` carries the raw keys).
- **Release run view** (`GET /v1/apps/{app}/releases/runs/{name}`): `origin` from the run's annotations, so it shows
  before the record exists. `chainId` stays the promotion's own.
- **Releases that came from a build**: `GET /v1/apps/{app}/releases?fromChain=<build chain id>` lists the releases
  whose `originChainId` is that chain (a malformed id is `400`; none is an empty list). Bounded by the app's release
  records, which one label-selected list reads.
- **Rollback** gets the same lineage: the origin is the build of the image being rolled back to (the target's own image
  and commit). A rerun keeps `rerun-of` and is unchanged.
- **The trace** is joined by `stage-preflight`; see [tracing.md](tracing.md#promotions-join-the-builds-trace).

**What the cluster policy checks.** The value-shape rule in the apron policy (`glidepath-api-pipelinerun-shape`) is
create-only, like the allowlist beside it (`isCreate`): glidepath-api never changes a run's annotations afterwards, and the
policy refuses it if it tried. glidepath-api retries a refused run without the lineage **only** when the refusal is the
annotation allowlist or the lineage shape rule (Forbidden or Invalid, naming "may carry only the annotations" or
"promotion-lineage"); any other refusal or error is reported as it is, and the run it resubmits is the same run less the
lineage annotations.

**Order of upgrades.** Each side tolerates the other being old. A new API against an old catalog stamps annotations
nothing reads: the promotion runs, with its own trace and no origin on its record (the API's answer and the run view
still show it). An old API against a new catalog stamps none: the record fields are empty and the trace is its own. A
cluster whose admission policy for glidepath-api's runs lists the annotations a run may carry (the platform's
`glidepath-api-pipelinerun-shape`, kept in the cluster repository) and does not know the lineage keys yet refuses the
run; the API then starts it again **without** the lineage and answers `origin unknown: the cluster's admission policy
for glidepath-api runs does not yet allow the lineage annotations`. Add the six keys to that policy to turn lineage on.

### Following a release run

`GET /v1/apps/{app}/releases/runs/{name}` (API 0.8.0, tier T0, `get` on `releases`) is the read that follows the run a
promote or rollback just started (its `pipelineRun`), from the moment of the click until the PR shows and beyond:

```json
{"name": "promote-prod-abc1234-0a1b2c", "kind": "release", "env": "prod", "cluster": "hangar-prod",
 "initiator": "user:default/jfillman", "status": "running", "startTime": "2026-10-31T10:00:00Z",
 "tasks": [{"name": "preflight", "taskRun": "...-preflight", "status": "succeeded", "startTime": "..."},
           {"name": "open-release-pr", "taskRun": "...-open-release-pr", "status": "running", "startTime": "..."}],
 "chainId": "7200a685-...", "prUrl": "", "changeRequest": "", "phase": "running", "record": null}
```

**`status` is one of `pending` (no status yet), `queued`, `running`, `succeeded`, `failed`, `cancelled`.** `queued` is a run
waiting for a concurrency slot: with the per-repository limit (Pipelines-as-Code `concurrency_limit`), runs beyond it are created
with `spec.status: PipelineRunPending` (condition `Unknown`, reason `PipelineRunPending`) and start when a slot frees. The API reads
that from the run's own spec and condition, not from the `pipelinesascode.tekton.dev/state` label or annotation (which can outlive
the wait). It was reported as `running` before; the value is new, so a client with a closed list should treat an unknown status as
"not finished". `phase` is `queued` while a record does not exist yet. The record's state machine is unchanged. Cancel
(`POST .../pipelineruns/{name}/cancel`) patches `spec.status` on a queued run exactly as on a running one; that Tekton then
cancels a pending run without starting it is Tekton's documented behaviour and has not been exercised here.

`tasks` is every task of the Pipeline in its own order (`status.pipelineSpec`), then its finally tasks, so one not
started yet is `pending` where it will run; `params` are the run's string params (`image-ref`, `git-url`,
`git-revision`, ...). The run and its TaskRuns come from the cluster (never cached: it is followed one run at a time); the chain id is
the preflight task's `chain-id` result, the PR and change request open-release-pr's `pr-url` and
`change-request-number` once it has them, and `record` the release record that chain id names
(`release-tracking-<chain-id>`). `phase` is the record's `state` as soon as there is one (`proposed`, `merged`,
`progressing`, `healthy`, ...), else the run's own: `running`, `failed`, `cancelled`, or `finished` (it succeeded
without writing a record). A PipelineRun that isn't a release run (`hangar.io/stage=release`) is `GP-API-400`. Once
Tekton has deleted the run, about an hour after it finished, it is `GP-API-404`: the record stays, and `GET
/v1/apps/{app}/releases` has it.

### Idempotency and dry run

As for a re-run: the run's name is `<promote|rollback>-<env>-<sha8>-` (Tower's `runName`) plus the first 6 hex
characters of `sha256(app + "/" + op + "/" + env + "/" + cluster + "/" + key)` in place of Tower's 3 random
bytes, cut at 63 characters, and the run carries `glidepath.hangar.io/idempotency-key-sha256` with the full hash.
The same key again hits AlreadyExists and answers `200` with `"replayed": true`; a name held by anything else is
`GP-API-409`. A retry after the PR opened answers the PR. `replayed` and `dryRun` are absent unless true, so the rest
of the answer compares field for field with Tower's `PromoteResult` and `RollbackResult`.

`?dryRun=true` or `X-Glidepath-Dry-Run: true` does every read and check, then the create as a server-side dry run
(admission, including `glidepath-api-pipelinerun-shape`, runs; nothing is stored), and answers `200` with the run as
`object`.

### The GitHub read token

The plan, the source and the dedupe read GitHub, and glidepath-api has no GitHub credential. For each request it
asks the broker (`cdevents-broker-auth`, `POST /github-read-token`, [release.md](release.md#the-github-read-token))
for a token, once per repo the request reads, authenticating with its own projected ServiceAccount token (audience
`github-read-token`, mounted at `/var/run/secrets/glidepath/broker/token`, read from disk on every mint). The broker
serves only the ServiceAccounts in `githubRead.callers` (default glidepath-api's), only for the app's own repos
(`<app>`, `gitops-<app>`, `gitops-infra-<app>`, each matched to a PaC Repository CR in the app's namespace and its
owner), and mints an installation token down-scoped to that one repository and to `contents`, `pull_requests` and
`metadata`, all read. The token lives for the request and is dropped with it: it is never cached, logged, returned,
or put in an error.

Each mint is a broker TokenReview and two GitHub calls. A promotion reads the gitops repo only after the plan and
the source, so it asks for that token at the start, alongside the plan's read; a rollback asks for it
while it reads the release records. A read that needs a token still being minted waits for that mint instead of
asking again, and a failed mint is not kept, so the request's next read of that repo asks again.

`GITHUB_OWNER` (the chart's `githubOwner`, from `platformCicdRepoUrl`) is the owner of every app repo; the API
never takes an owner from the request.

### Who may promote

`promote` and `rollback` (and reissue, which is a promote) on `environments.glidepath.hangar.io` in the app's namespace, held by the chart's
`glidepath-api-releaser` ClusterRole and bound cluster-wide by `api.releasers` (empty by default), or app by app with
a RoleBinding. It holds no read and no re-run: an operator is not a releaser, and a releaser that should read the
plans needs `glidepath-api-reader`. As for every write, a delegate must name the person (`GP-AUTH-004`) and the API
trusts the delegate's own check of them (Tower's owner permission).

glidepath-api's own ServiceAccount needs `get` on `triggertemplates.triggers.tekton.dev` (new) and the `create` on
`pipelineruns` and `list` on ConfigMaps it already holds. The runs are Glidepath's shape (a cluster-resolver
`pipelineRef` into `platform-catalog`, SA `pipeline-runner`, an `emptyDir` workspace, a hostAliases-only podTemplate,
no PaC annotations), so the [shape policy](#who-may-write) admits them unchanged (checked 2026-10-29 with a
server-side dry run on hangar-dev as `system:serviceaccount:platform-system:glidepath-api`). Since phase 6 it admits an
InfraService's `infra-<name>-cicd` namespace as well as an app's.

## Resync the onboarding files

Tier T2, platform admin (change-aware release gates CG-10). After a platform upgrade the onboarding templates in an app's ConfigMap are
newer than the `.tekton/` files in its repositories; a resync delivers them. This route starts one, **through a pull request**:

`POST /v1/apps/{app}/onboarding/resync` with an `Idempotency-Key` and an optional body `{"version": "<label>"}` (default: the catalog
version `api.catalogVersion` configures; a request with neither is `400`). It creates the app's `resync-onboarding` PipelineRun from the
TriggerTemplate glidepath-app renders into its `-cicd` namespace (cluster-resolver Pipeline `resync-pr`, SA `pipeline-runner`: the shape
policy admits it unchanged). That run opens a pull request on the app repository (an InfraService's `gitops-infra-<name>`) changing one line
of `cicd.yaml`, `# glidepath-resync: <version>`; **a person merges it**, and the merge fires the app's existing `onboarding-resync` trigger.
The API cannot push, merge or open a pull request itself (its GitHub token reads only), so there is no direct push to `main` and Clearance
sees a reviewed merge. [onboarding-mechanics.md](onboarding-mechanics.md#resync-through-a-pr-not-a-push-to-main) has the whole path.

`POST /v1/onboarding/resync` is the fleet form: the same for every app and InfraService with a `-cicd` namespace, or the names in
`{"apps": [...]}` (at most 100). Each app's row carries its own `pipelineRun` or `error` (an app that does not render the template yet is
refused with a hint); the call is `201` when any run was created and `200` for a replay or dry run. The same `Idempotency-Key` replays every
run.

**Who may:** `resync` on `onboarding.glidepath.hangar.io`, in the app's namespace for the one-app form and cluster-wide for the fleet form.
The chart's `glidepath-api-onboarding-admin` ClusterRole holds it and `api.onboardingAdmins` binds it (empty by default). It is not a
reader, operator or releaser role, and none of those hold it. A delegate must send `X-Glidepath-On-Behalf-Of`. Dry run and the audit line
are as for promote (the audit line carries `version`, `created`, and for the fleet form the apps that failed).

**Refused:** `400` for a version that is not a plain label (letters, digits, `. _ + -`, 64 at most), `apps` on the one-app form, or an
invalid key; `403` without the verb; `404` for an unknown app named in `apps`; `422` when the app has no `resync-onboarding` template yet;
`503` when the API is not configured for it. The run itself fails (not the request) when the repository has no `cicd.yaml`.

## Validate a cicd.yaml change

`POST /v1/apps/{app}/cicd/validations` (API 0.7.0, tier T0) says what a change to the app's `cicd.yaml` would mean,
before anyone opens the pull request: the verdict the
[`cicd-validate` check](contract.md#enforced-in-app-pull-requests-the-cicd-validate-check) will give that PR. It
needs `validate` on `cicd.glidepath.hangar.io` in the app's namespace, which `glidepath-api-reader` grants. It writes
nothing: a POST only because it carries a body.

Send exactly one of:

- `patch`: an RFC 7386 JSON merge patch on the file as it is (keys to set, `null` to delete), or
- `content`: the whole file after the change, as YAML text;

with `baseRef` (a branch, tag or commit; unset is the default branch) and `agent` (`true` also applies the
`GP-SCOPE` rules, what an agent may change). The API reads `cicd.yaml` from the app's repo (an InfraService's
gitops repo) at that ref with the [broker's read-only token](#the-github-read-token), applies the patch, and hands
the result and the base to the validator. The answer is 200 whether or not the result is valid:

```json
{"valid": false,
 "needsPerson": [],
 "problems": [{"pointer": "/governance/sast", "rule": "GP-SCOPE-002", "severity": "error",
               "message": "/governance/sast loosened (true -> false)",
               "hint": "An agent may turn a gate on or make it stricter, never the other way."}],
 "changes": [{"pointer": "/governance/sast", "change": "changed", "before": true, "after": false, "agentScope": "tighten"}],
 "summary": "1 error(s): GP-SCOPE-002; 1 change(s): /governance/sast true -> false",
 "base": {"repo": "jfillman/gate-api", "ref": "HEAD", "sha": "7f3c…", "present": true},
 "resulting": "apiVersion: platform/v1\n…",
 "contractVersion": 2}
```

`needsPerson` (contract version 2) is, for an `agent: true` change that is otherwise valid, what only a person may
merge: a Flight environment added or changed, a release step into one, a new environment's `cluster` and
`production` (the contract's [`propose` class](contract.md#propose-what-an-agent-may-change-only-in-a-pull-request-a-person-merges)).
It is not a problem: the change is valid, and the caller that opens the pull request marks it human-merge. The field is
always there, empty when nothing needs a person, and empty when the change is invalid (a refusal is the answer then).
`changes[].agentScope` can read `propose`.

`changes` is every field the change touches, each with the contract's `agentScope`, so a caller can tell a person
what it is about to propose. A file missing at the base is compared with an empty one (every field counts as
added). The patch is applied to the file's own text (the YAML edited as a node tree, blank lines put back), so
`resulting` is the file as it was with only the patched lines changed: comments, key order and quoting stay, a
removed key goes with its comments, and a new key lands at the end of its mapping. A caller can commit it as it is.

**The validator is a sidecar.** The API image is distroless, and the rules are Python (`tools/glidepath-validate`
and `tools/cicd_scope.py`, the files the PR check runs; Clearance reads the scope rules from `GET /v1/contract`). The chart runs the
`glidepath-validate` image (`cicdValidatorImage`, kept current by `validate-image-ci`) beside the API as
`glidepath validate --serve 127.0.0.1:8081`, and the API posts to it on the pod's loopback (`VALIDATOR_URL`). So the
API carries no second copy of the rules, and a contract change reaches the check and the API in one bump. When the
sidecar doesn't answer, the call is `GP-API-502`.

Refusals are `GP-API-400`: neither or both of `patch` and `content`, a patch that isn't an object, a `baseRef` that
isn't a ref of the repo, or a base file a patch can't be applied to (not a YAML mapping).

## Ref protection

`GET /v1/apps/{app}/ref-protection?repo=<owner>/<name>&ref=<full ref>&sha=<commit>` (tier T0; API 0.13.0 changed what it answers) says whether
**every commit being released was reviewed**: it arrived on the protected branch through a merged pull request that someone other than its author approved.
It is the platform's second layer behind the admission policy's name check (security.md, [Ref protection](security.md#ref-protection), which has the rules and
the reason for each): the privileged Pipelines call it as their first task, with the repository, ref and sha Pipelines-as-Code recorded on the run, and refuse
the run unless the verdict is `protected`. It needs `get` on `refprotection.glidepath.hangar.io` in the app's namespace: `glidepath-app` grants it to that app's
`pipeline-runner`, nothing else. `repo` must be one of the app's own repositories under the platform's owner (a source repo, its gitops repo, or where its
`cicd.yaml` lives).

```json
{"verdict": "unreviewed", "repo": "jfillman/shop", "ref": "refs/heads/main", "sha": "7f3c…", "kind": "branch", "mainLike": true, "branch": "main",
 "reasons": ["review evidence is incomplete: 1 of 3 commits have no approved pull request (main, range 91ab…..7f3c…)"],
 "missing": ["4d5e6f7: no pull request: pushed to main directly (a direct push, a force push or an administrator's bypass)"],
 "evidence": {
   "branch": "main", "mode": "range", "from": "91ab…", "fromRelease": "gitops-shop#412", "to": "7f3c…",
   "commits": [{"sha": "4d5e…", "reviewed": false, "reason": "no pull request: pushed to main directly (…)"},
               {"sha": "7f3c…", "pullRequest": 12, "reviewed": true}],
   "pullRequests": [{"number": 12, "url": "https://github.com/jfillman/shop/pull/12", "opener": "alice", "merger": "alice", "mergedAt": "2026-11-10T10:00:00Z",
                     "mergeCommit": "7f3c…", "head": "c0ffee…", "commits": ["c0ffee…"], "authors": ["alice"], "approvers": ["bob"], "reviewed": true}],
   "openers": ["alice"], "mergers": ["alice"], "approvers": ["bob"],
   "unreviewed": [{"sha": "4d5e…", "reason": "no pull request: pushed to main directly (…)"}],
   "accepted": [], "calls": 9},
 "configuration": {"state": "unprotected", "reasons": ["branch main is not protected as required: missing …"], "bypass": []}}
```

`verdict` is one of `protected` (every commit of the range has review evidence), `unreviewed` (some commit does not: `missing` lists up to 20 lines, one per
commit, and `evidence.unreviewed` all of them) or `unverifiable` (GitHub did not show enough: a read that failed, a range of more than 250 commits, a last
release that cannot start the range, a ref that is not a protected branch). Only `protected` is a yes. `unprotected` and `unavailable` are gone.
A broker or host that does not answer at all (transport, a rate limit past the bounded retries) is 502, never a verdict, and the caller refuses on it too.
Otherwise the answer is 200, carries `reasons` a person can act on, and is never cached: every call reads GitHub again with the broker's per-request read-only
token ([below](#the-github-read-token); contents, pull requests and metadata). Each list is paged and bounded, and one check makes at most 400 evidence reads.

**The range.** `evidence.mode` is `range` (the commits after `evidence.from`, the newest release the app's **gitops repository** corroborates, up to `to`) or `first`
(`to` alone: the gitops history shows no release of the app, or `to` is at or before a release). A release is a merged pull request in the gitops repository that
one of `api.pipelineLogins` opened, with `X-App-Repo`/`X-App-Commit` trailers and a manifest whose image tag ends in that commit; it must be an ancestor of `to`
per GitHub and its own commit must have review evidence. Release records (`release-tracking-*` ConfigMaps) are **not** read: the pipeline's account can write and
delete them. A gitops history that shows an earlier release but yields no baseline is `unverifiable`, never `first` (security.md, "The range", says what stays open).
An approval counts only if GitHub says its author may push to the repository (GraphQL `authorCanPushToRepository`, recorded as `approverCanPush`); a merge commit that is not the pull request's head must be GitHub's (web-flow, verified), and a rebase-merged pull request's landed commits must have the reviewed head's content, file by file (security.md; 3 more reads per rebase-merged pull request).

**What the Clearance gate's proposer can read.** The same endpoint, called for a release's source commit (`repo` the source repository, `ref` the protected
branch, `sha` the released commit): `evidence.commits` (each commit and the merged `pullRequest` that brought it into the branch), `evidence.pullRequests` (opener,
merger, `approvers`, the pull request's `commits` and the GitHub accounts that `authors` them) and the distinct, sorted `evidence.openers`, `mergers` and `approvers`.
These are GitHub-authenticated accounts, resolved by one implementation (`glidepath/api/internal/refprotection`), so the shell resolution in the proposer
(glidepath#247's `release-source.sh`) can be replaced by this call. It answers `unreviewed` (with the same evidence) for a range that has commits without a pull
request: the proposer reads `evidence` whatever the verdict.

`configuration` is what the host's rulesets and branch protection say (`state`: `protected`, `unprotected`, `unavailable`, `unverifiable`; `bypass`, `notes`,
`protectedBy`), **informational**: it never decides the verdict, and a read that failed is reported there. A ruleset's bypass list is shown only to a token that
may administer the repository, so with the read-only token it usually says "not shown".

Reruns, promotes and rollbacks started through this API carry a stamped origin (`glidepath.io/origin-ref`, `origin-sha`) that this endpoint verifies for
their guard: a rerun copies the original run's, promote and rollback stamp the release's commit and the first protected branch (security.md, Ref protection).

`mainLike` says whether the ref is a protected branch name or matches `TAG_REF_PATTERN` (the chart's `cicdRunAdmission.tagRefPattern`): a build of any other ref
(a side branch) writes no main image, so the build's task passes it; a privileged Pipeline ignores it. A branch ref that is not one of `PROTECTED_BRANCHES` (the
chart's `cicdRunAdmission.protectedBranches`) is `unverifiable` with no GitHub read; a tag's range is read against the first protected branch that holds its commit.
`PIPELINE_LOGINS` (the chart's `api.pipelineLogins`) names pipeline accounts whose approval never counts, besides every account GitHub types Bot or names `[bot]`.

GitHub endpoints used, all with the one token of the request: `GET /repos/{o}/{r}/compare/{base}...{head}`, `commits?sha=`, `commits/{sha}`, `commits/{sha}/pulls`, `pulls/{n}`, `pulls/{n}/commits`, and in the gitops repository `pulls`, `pulls/{n}/files`, `issues/{n}/timeline` and `contents/{path}?ref=` (**Contents** and **Pull requests: read**), plus one read-only GraphQL query, `POST /graphql` (`/api/graphql` on GitHub Enterprise Server), for each pull request's reviews (`state`, `author`, `authorCanPushToRepository`, `commit{oid}`), and, for the informational configuration, `rules/branches/{branch}`, `rulesets`,
`rulesets/{id}` and `branches/{branch}/protection` (**Metadata: read**; classic protection needs Administration: read, so it is reported as not shown).
The count per check is in security.md ("Calls per check"). `ref` may not contain empty, `.` or `..` segments or encoded characters (400); the all-zero sha and a sha
that is not a commit (an annotated tag object) are refused (400 / `unverifiable`).

## Gate verdicts

`POST /v1/apps/{app}/pipelineruns/{name}/gate-verdict` (tier T1, API 0.14.0) records the verdict of the gate run `{name}` for its commit in
the release record's **gate ledger** (`gate.<sha12>.<gate>`), the promotion fan-in's record that lets two gates finishing together see each
other (registries.md). It is pipeline trust T4's home for that write (W-8; hangar `specs/plans/w8-gate-verdict-record-service.md`): with
the catalog's `promotion.gateLedger.writer: api`, the `promotion-ready` step of `comment-pr-check-result` calls it instead of patching the
record, so no task account needs a ConfigMap write for the ledger. It is not for people or agents.

- **Who.** A projected ServiceAccount token for audience `glidepath-gate-verdict` (the Task mounts it, 600 s), checked by a TokenReview
  that names that audience: the pod's default token, or a token for any other audience, is 401. The user must be one of
  `api.gateVerdict.serviceAccounts` (default `pipeline-runner`) of the app's own namespace, and the token's pod (TokenReview's
  `authentication.kubernetes.io/pod-name` and `pod-uid`) must be the `comment-pr` finally pod of `{name}`: labels `tekton.dev/pipelineRun`,
  `tekton.dev/pipelineTask=comment-pr`, `tekton.dev/task=comment-pr-check-result`, `tekton.dev/memberOf=finally`, and a TaskRun that run owns.
  Anything else is 403 `GP-GV-403`. No SubjectAccessReview (no virtual resource to grant), no `X-Glidepath-On-Behalf-Of`.
- **What.** The body is not read. From the cluster: the pull request (label `pipelinesascode.tekton.dev/pull-request`), the commit
  (annotation `pipelinesascode.tekton.dev/sha`), the pull request URL (its `repo-url` annotation, a `gitops-<app>` repository), the gate
  (the caller's comment-pr TaskRun's `gate-name`), and the verdict: `success` when every task of the run's resolved Pipeline
  (`status.pipelineSpec.tasks`) is done (or skipped by a `when` expression, directly or through a parent; a task skipped because the run was cancelled, stopped or timed out is not done) and the only failed ones are `-advisory` tasks, otherwise `failure`. Only TaskRuns owned by this run (its uid) count. A success past
  `startTime` + `timeouts.tasks` (else `timeouts.pipeline`) is `failure`; within 60 s of it nothing is recorded (`deferred`). A run without a
  pull request or commit, or not of a gitops repository: 422 `GP-GV-422`.
- **`n/a` (change-aware release gates, CG-4).** A gate that does not apply to the head's change kind is recorded as `n/a`, never as
  `success`, but never on the run's word. When a green run's classify step (its TaskRun results `change-kind`, `applicability`,
  `classification-source`) says `n/a`, the route checks the claim against glidepath-api's own stored classification of that head
  (the `change-kind-pr-<n>` ConfigMap, [Change classification](#change-classification)) and the `release-guardrails` ConfigMap
  of the catalog namespace (`platform-catalog`, `matrix.json`), recomputing the gate's applicability with the catalog's rules (the
  judged kind: an unknown kind, or a config change needing a render check, is an image release; the gate's effective value; the
  gate's `narrow` facts). Agree (same kind, the matrix says `n/a`, the run claimed it from glidepath-api's answer): the verdict is `n/a`. Disagree, or
  anything cannot be checked (no stored classification, no matrix, a run that fell back, a store that is not configured): the verdict
  is `failure` with the reason "classification mismatch: ..." and that is what the ledger holds. A run that claims `run` or `advisory`
  is `success` as before, and a failed task is `failure` whatever it claims. glidepath-api reads the matrix as its own account
  (every ServiceAccount may read the ConfigMap).
- **Write.** A merge patch of `gate.<sha12>.<gate>` and `gateRun.<sha12>.<gate>` (`<created> <run> <uid>`) into the release record whose `prUrl` is
  that pull request, carrying the record's `resourceVersion`, retried up to 5 times on a conflict, as glidepath-api's own account
  (glidepath-app's Role `glidepath-api-gate-ledger`: `configmaps` `patch` in the app's namespace; the control plane's `gate-ledger-writes`
  policy, Deny, admits only those keys of an existing release record and nothing else of it: labels, annotations, owners, finalizers,
  `immutable` and `binaryData` stay as they were). Once per run: a second call is `already-recorded`; a run created
  before the one that last wrote is `superseded`. No record: `no-record`. `?dryRun=true` writes nothing.
- **Answer.** `{outcome, gate, sha, pullRequest, prUrl, verdict, record, key, reason, ledger}`, `ledger` being this commit's
  `gate.<sha12>.*` entries after the call.

### Orchestrated gates: child runs and the gate plan

In orchestrated mode (hangar `specs/glidepath-gate-orchestration/spec.md`, GO-1) one Pipelines-as-Code run per pull request, a `gates-`
run of the catalog Pipeline `gate-orchestrator`, classifies the head once, records n/a for the gates that do not apply, and starts each
applicable gate as a **child** PipelineRun with an ownerReference to it. An ownerReference is set by whoever creates the object and
Kubernetes does not authenticate it, so it is never the proof: the gates- run registers each child with glidepath-api first, and a
child's verdict is accepted only for a registered name and uid. API 0.18.0. Fanout mode (one PaC run per gate) is unchanged.

- **Who.** Both routes take only a projected ServiceAccount token for audience `glidepath-gate-orchestrator` (a `glidepath-gate-verdict`
  token, a default token or any other is 401). The user must be one of `api.gateOrchestrator.serviceAccounts` (default
  `gate-orchestrator`) of the app's own namespace, and the token's pod (`pod-name`, `pod-uid`) must be the named task's pod of the run
  `{name}`, with a TaskRun that run owns, as for gate verdicts. `{name}` must be a `gates-` run Pipelines-as-Code started for a pull
  request (its `pull-request` label, `sha` and `repo-url` annotations), else 422 `GP-GV-422`. Anything else is 403 `GP-GV-403`.
- **`POST /v1/apps/{app}/pipelineruns/{name}/children`** (`registerGateChild`, T1). Called by the `run-gates` pod (labels
  `tekton.dev/pipelineTask=run-gates`, `tekton.dev/task=gate-orchestrator-run-gates`, `tekton.dev/memberOf=tasks`) for each child it
  created, before the child can report. Body `{"name": "<child>", "uid": "<child uid>", "gate": "<gate>"}` (unknown fields: 400).
  The gate must be in the `release-guardrails` matrix, and the child must exist with that uid and exactly one controlling
  ownerReference, to `{name}` with its uid (422 otherwise; no such child: 404). The registration is written once to the ConfigMap
  `gate-children-<name>` of the app's namespace, labelled `hangar.io/subcomponent=gate-children`, key the child's name, value
  `<uid> <gate>`, at most 64 children. Its only owner is the gates- run, so Kubernetes deletes it with that run (PaC prunes old runs);
  a later gates- run has its own. Answer `{outcome, parent, child, uid, gate, store}`: `registered`, or `already-registered` for the
  same registration again while the child exists (the child is checked first: once it is deleted, a retry is 404); the same name with another uid or gate is 409 `GP-GV-409`.
- **A child's verdict** is the same `POST .../pipelineruns/{child}/gate-verdict` call from its `comment-pr` pod, with every rule
  above (token, pod binding, verdict rule, once per run, superseded). A run with a PipelineRun ownerReference is a child; it is
  accepted only when its one controlling ownerReference names a gates- run that exists with that uid, that run's store registered
  the child's name with the child's uid, and that run was started by PaC. The gate comes from the registration; the pull request,
  commit and repository from the parent's PaC labels and annotations; nothing is read from the child's labels or params. A run
  without such an owner that carries a gates- run's PaC labels (`original-prname`), or whose name a gates- run registered, is 403:
  copied labels never make a gate run.
- **`POST /v1/apps/{app}/pipelineruns/{name}/gate-plan`** (`recordGatePlan`, T1). Called by the `plan` pod (labels
  `tekton.dev/pipelineTask=plan`, `tekton.dev/task=gate-orchestrator-plan`, `tekton.dev/memberOf=tasks`). Body
  `{"changeKind": "config", "classificationSource": "api", "notApplicable": ["sast", "sbom"]}`; every listed gate must be in the
  matrix (422). Each n/a claim is checked as a fanout run's classify step is: `n/a` only when glidepath-api's own stored
  classification of the head and the matrix agree (and the plan's classification came from glidepath-api), otherwise `failure`
  with "classification mismatch: ...". Each gate is written as above (`gateRun` stamped with the gates- run; once per run; never
  over a later run). Answer `{sha, pullRequest, prUrl, verdicts: [<gate-verdict answer>...], ledger, headVerdicts}`. `headVerdicts`
  (0.19.0) is every gate's entry for this commit after the call, listed or not: `{"sast": {"verdict": "success", "run": "...",
  "runCreated": "..."}}`. There is one entry per gate, from the newest run that recorded one; an entry without its `gateRun` marker is
  left out, and a pull request without a release record gives `{}`, as does a ledger that could not be read after the verdicts were
  written (nothing is skipped then). `notApplicable` may be empty: the plan task then only reads, to
  skip the gates that already passed on a retest.
- **Store and policy.** glidepath-api writes the registration store as its own account, with the `configmaps` `create` and `patch` it
  already holds in each app's namespace (`glidepath-api-change-kind`, `glidepath-api-gate-ledger`). The control plane's
  `gate-children-writes` policy (Deny, `cicdRunAdmission.gateChildrenActions`) lets only glidepath-api create or add a key to a
  `gate-children-*` ConfigMap, never change or remove one, and requires the name, label, one owner (the gates- run it is named
  for) and `<uid> <gate>` values. It deletes only from the garbage collector (with the gates- run), the namespace controller and
  glidepath-api, so a registered name can never be registered again with another uid; only the garbage collector may remove the
  owner (orphan propagation). `gate-ledger-writes` does not match these stores. A `gates-` run that itself has a PipelineRun owner
  is not one PaC started: both routes answer 422.

## Change classification

`POST /v1/apps/{app}/pulls/{n}/classification?head=<sha>` (tier T0, API 0.15.0; `fileClasses` 0.16.0) says what kind of change gitops pull request
`{n}` is at commit `head`, so each release gate can decide whether it runs, runs as advisory or does not apply (hangar
`specs/plans/change-aware-release-gates.md`, CG-1). `GET` on the same path reads the stored answer. It needs `create` (POST) or
`get` (GET) on `classifications.glidepath.hangar.io` in the app's namespace: `glidepath-app` grants both to the app's
`pipeline-runner`, and `glidepath-api-reader` grants `get`.

| Kind | When |
|---|---|
| `image-release` | a new image reference appears in a deployable file and it is not an eligible rollback, or any doubt (`failClosed`) |
| `rollback` | every new image reference of an environment is its release image, returning to an image that ran healthy as one of the last five healthy releases of that app, environment and cluster (ADR-0021 decision 8, the rule of `extract-promoted-image`'s `rollback-eligibility` step, unchanged) |
| `config` | deployable files changed semantically, and no image reference is new |
| `no-op` | comments, whitespace or key order only, or no deployable file changed (`.tekton/`, `releases/`, docs) |

```json
{"v": 1, "classifier": "glidepath-api/changekind 2", "repo": "acme/gitops-shop", "pr": 96, "prUrl": "https://github.com/acme/gitops-shop/pull/96",
 "base": "<sha>", "head": "<sha>", "kind": "config", "renderCheck": "none", "computedAt": "2026-11-24T10:00:00Z",
 "reason": "prod-1/staging: configuration changed (prod-1/staging/values.yaml: rollout.replicas); no new image reference",
 "envs": [{"cluster": "prod-1", "env": "staging", "kind": "config", "renderCheck": "none", "images": {"base": [], "head": []},
           "files": ["prod-1/staging/values.yaml"], "fileClasses": ["values"],
           "changed": ["prod-1/staging/values.yaml: rollout.replicas"], "reason": "..."}],
 "outcome": "computed", "record": "release-tracking-<chain>", "recordCopy": "copied"}
```

- **What it reads.** Only the pull request's own diff, through GitHub with the broker's per-request read-only token
  ([below](#the-github-read-token)): `pulls/{n}`, `pulls/{n}/commits` (only when `head` is not the current head: it must be one of
  the pull request's commits, else 422; past GitHub's 250-commit list it fails closed, unstored), `compare/{base}...{head}`
  (removed and renamed files included) and `contents/{path}?ref=` for each deployable file at the comparison's merge base and
  at `head`, plus a cluster directory's listing for a `<cluster>/<file>` such as `base.yaml`. Never
  the branch name, the pull request's text or commit trailers.
- **Deployable files** are the gate templates' predicate (YAML under `<cluster>/<env>/`, `values*`, `release*`, `base*`,
  `kustomization*` files) minus `.tekton/` and `releases/`, plus the template side of an own chart under `<cluster>/<env>/`
  (`.tpl`, anything under `templates/`, `Chart.yaml`, `Chart.lock`, a packaged subchart under `charts/`), which is not parsed
  and needs a render check. An own chart's values files (any other YAML or JSON) are parsed like every values file. `<cluster>/<env>/...`
  feeds that environment, `<cluster>/<file>` every environment directory of the cluster, a root file the whole repository.
- **Image references** are any value under a key named `image` or `images`: `release.image` and `rollout.image`, component
  images (a string in an `images` map is one), a raw manifest's container images, a kustomization's `images` and
  `helmCharts[].valuesInline`. A reference is new when the head holds it and the base of the same environment's changed files
  does not, so removing or renaming a workload in place, or removing an image, is `config`. Each side of a file counts for the
  environment its own path feeds: a manifest moved from staging to prod is a removal in staging and new images in prod. A
  setting under an image key (`pullPolicy`) is configuration.
- **Rollback eligibility** is the catalog's rule unchanged, with one addition: when the returning release image pins a digest,
  the healthy release must have recorded that digest (`imageDigest`). Release records that cannot be read fail closed, unstored.
- **`fileClasses`** (API 0.16.0, classifier `glidepath-api/changekind 2`, CG-3): the classes of each environment's changed files,
  both paths of a renamed file included: `values` (a path ending in `values.yaml` or `release.yaml`, or in `/base.yaml`: the
  values gate's own trigger predicate), `chart` (an own chart's template side), `kustomization` and `manifest` (any other
  deployable file). It is the fact a gate's matrix row narrows on: the values gate is `n/a` on a config change that touches no
  values file (glidepath-catalog's `narrow`, docs/admin/release-guardrails.md "Change kinds"). An answer stored by changekind 1
  has no `fileClasses`, and a gate never narrows on it.
- **`renderCheck: required`**: a chart pin (any value under `targetRevision`, `repoURL`, `chart` or `helmCharts`, in a new
  or removed subtree or file too), an own chart's template side or a remote kustomize base changed, so only a render can show whether images changed (the render backstop, CG-3).
- **Fail closed.** A file that does not parse (a duplicate key included), a comparison of 300 files or more (GitHub lists at
  most 300), more than 100 deployable files, a document that expands past 200,000 nodes (aliases included), or a file too large
  for the contents API make it `image-release` with `failClosed: true`, stored. A read that failed does too, but that answer is
  not stored (`outcome: unstored`, `unstoredReason: read-failed`): the next ask computes it again, unless another ask stored an
  answer meanwhile, which is then returned. A classification that does not fit in the store (1 MiB per ConfigMap) is
  `image-release`, fail closed, `unstored` with `store-full`.
- **Computed once per head.** Asks for the same head on one replica wait for one computation. The answer is stored
  write-once in the ConfigMap `change-kind-pr-<n>` of the app's namespace (key `head[:12]`, labels
  `hangar.io/subcomponent=change-kind`, `hangar.io/app`, `hangar.io/pull-request`), so two replicas that compute at once agree
  on the first write, and a later ask returns that answer whatever changed since (a release turning healthy, a new release
  record). `outcome` is `computed`, `stored`, `unstored` or `dry-run` (`?dryRun=true` stores nothing). glidepath-api writes it
  as its own account (glidepath-app's Roles `glidepath-api-change-kind`, create, and `glidepath-api-gate-ledger`, patch); the
  control plane's `change-kind-writes` policy (Deny) admits only glidepath-api, only `<sha12>` keys, and never a change to a
  stored one. The release-record sweeper deletes a store once its newest classification is past `RECORD_TTL_DAYS` (14).
- **On the release record.** When a release record's `prUrl` is the pull request, the stored answer is also copied onto it as
  `changeKind.<sha12>`, once (`gate-ledger-writes` admits adding that key, never changing it). `recordCopy` says `copied`,
  `already-copied`, `no-record` or `failed: <why>`; a failed copy never fails the call, and the next ask tries again.

## Live and archived reads

A PipelineRun lives in the cluster while it runs and for about an hour after it finishes, until Tekton deletes it;
Tekton Results archives it for 30 days. The API reads each from where it is:

- **Archived** (`GET /v1/apps/{app}/runs...`, `GET /v1/runs`): Tekton Results, through `tekton-results-relay`.
  Finished runs only, trimmed to what Tower shows, cached (lists a minute, runs 7 days, logs an hour).
- **Live** (`GET /v1/apps/{app}/live...`, `GET /v1/live...`): the API server, with glidepath-api's own
  ServiceAccount. Every PipelineRun and TaskRun as the cluster lists them right now, `metadata.managedFields`
  dropped and nothing else changed. Lists are cached 2 s at most, so several people watching the same view cost one
  list; logs are never cached.

A run in flight is only live; a run older than an hour is only archived; for the hour in between it is both, and a
client that merges the two dedupes by the PipelineRun's uid (the archived run's `result`).

**Live step logs.** `live/taskruns/{taskRun}/logs/{container}` reads the TaskRun in the app's namespace, takes its
`status.podName`, and returns that pod's log for `container` (a step is `step-<name>`) with the container runtime's
timestamps, as `kubectl logs --timestamps` does. The namespace always comes from the app; the pod always from the
TaskRun, never from the request. A container the pod doesn't have, or one that hasn't started yet, is `GP-API-400`.
A TaskRun or pod that is gone, or a TaskRun with no pod yet, is `GP-LIVE-404`: once the run has finished, read the
archived log instead.

**Pushed, not polled.** `GET /v1/apps/{app}/live/stream` (API 0.8.0, `list` on `runs`, like `live`) is the same
answer as server-sent events: `event: snapshot` with every PipelineRun and TaskRun when it opens (the `live`
shape), then `event: change` for each object that appears or moves, `{"type":"upsert","kind":"TaskRun","name":
"...","object":{...}}`, or goes, `{"type":"delete","kind":"PipelineRun","name":"..."}`. A comment line every 15 s
keeps proxies from closing it. There is no resume: a reconnect gets a fresh snapshot, which is the whole state,
and a viewer that falls behind (256 changes queued) is closed with a `: lagged` comment and reconnects. Until
2026-10-31 Tower's CI/CD tab polled `live` every 6 s per open tab, about 760 calls an hour each, every one through
the dev cluster's API server proxy; a stream is one connection.

On each replica one watch per namespace serves every viewer of it: it lists the namespace's PipelineRuns and
TaskRuns every 2 s (through the same 2 s cache the polling reads use) and diffs by `resourceVersion`. It starts
with the namespace's first viewer and stops with its last, so a namespace nobody watches costs nothing. A list
rather than a Kubernetes watch keeps glidepath-api's RBAC as it is. A replica serves at most 200 streams
(`LIVE_MAX_STREAMS`); one more is `GP-API-503`, and the viewer polls `live` instead.

**The fleet.** `GET /v1/live` is every PipelineRun in the cluster; `GET /v1/live/taskruns?pipelineRuns=a,b` is the
TaskRuns of just those runs (by their `tekton.dev/pipelineRun` label; at most 200 distinct names, each a lower-case
DNS name of at most 63 characters; none asked, `{"taskRuns":[]}`). `GET /v1/runs` is `GET /v1/apps/{app}/runs` for
every namespace at once (Results' `parents/-`), the same rows plus `namespace` (the Result's parent) and `app` (from
`app-<app>-cicd` or `infra-<app>-cicd`; absent for any other namespace). All three take `app=` to keep to one app's
namespace, and are authorized like the [events](#events) routes: cluster-wide without `app=`, in the app's namespace
with it. `glidepath-api-reader` bound through `api.readers` is cluster-wide, so Tower's read identity passes.

**What glidepath-api itself may read for this.** Its ClusterRole adds `list` on `pipelineruns`, `get` and `list` on
`taskruns`, and `get` on `pods` and `pods/log`, all cluster-wide (apps are onboarded after install). Nothing else:
no pod list, no exec, no secrets beyond the existing `registry-credentials`.

### Previews

`GET /v1/apps/{app}/previews` (API 0.10.0) lists the app's [preview environments](ephemeral-environments.md), one per
PR labelled `preview`, newest PR first. Each entry has the PR and its URL, the Argo CD Application and the namespace
it deploys into (`app-<app>-pr-<n>`), the PR's image and head SHA, Argo CD's sync and health, when the preview was
created, and the app's Service with the `kubectl port-forward` that reaches it (a preview has no route). It is read
only: a preview starts when the label is added and ends when it is removed or the PR closes. It reads the
Applications with glidepath-api's own identity (`list` on `applications.argoproj.io`, `get` on Services) and
authorizes the caller like `GET /v1/apps/{app}/environments` (`list environments` in the app's namespace), so any
reader, Tower and Clearance included, may call it.

### The fleet's release records

`GET /v1/releases` is every `release-tracking` ConfigMap (label `hangar.io/subcomponent=release-tracking`) in the
cluster, each as `{"name", "namespace", "labels", "data"}` (`labels` and `data` are `{}` when empty, never null), so
Tower's `toReleaseRecord` can fall back to the `hangar.io/app`, `env` and `cluster` labels as it does now.
`GET /v1/releases/events` is the Events Glidepath's sweeper writes about them: reason `ReleaseStalled` or
`ReleaseDrift` (one list per reason, by field selector), involvedObject a ConfigMap named `release-tracking-*`, each as
`{"reason", "namespace", "recordName", "message", "at"}`: `namespace` is the involvedObject's (else the Event's),
`at` is `lastTimestamp`, else `eventTime`, else `firstTimestamp`, else `creationTimestamp`, in RFC 3339 UTC, and
absent when none is set. Both take `app=` (that app's namespace; the records also only that app's
`hangar.io/app`) and are authorized like the other fleet reads: `list releases` cluster-wide without `app=`, in the
app's namespace with it. Neither is cached (one ConfigMap list, two Event lists). `GET /v1/apps/{app}/releases`
is unchanged. For this glidepath-api's ClusterRole adds `list` on core `events`, cluster-wide (it already lists
ConfigMaps for the per-app records).

### Paging and ETags

`GET /v1/live`, `GET /v1/releases` and `GET /v1/releases/events` page and carry an ETag (contract 0.9.0).

- **Paging.** Pass `limit` (1 to 1000) to get at most that many items, sorted by namespace and then name. An Event is
  sorted by everything it says, since it has no name in the answer. When more items follow, the answer has
  `continue`: pass it back with the same `limit`. The next page starts after the last item served, so items that
  come or go between pages are neither repeated nor skipped. Without `limit` the list is whole and in its usual order,
  as before 0.9.0.
- **ETags.** Every answer has an `ETag`, a hash of its bytes, and `Cache-Control: private, no-cache`. A poller that
  sends the ETag back in `If-None-Match` gets 304 with no body while the answer is unchanged. The call is still
  authenticated and authorized first, so a 304 never reaches a caller who may not read the list.

```shell
# the first 50 release records, then the rest page by page
curl -s ".../v1/releases?limit=50" | jq -r .continue
curl -s ".../v1/releases?limit=50&continue=<token>"
```

## Explain

`explain` reads the run and each failed TaskRun's archived log. For each one, it takes the first step
that exited non-zero and tests that step's lines, plus the TaskRun's condition message, against the
contract's `knownFailures` (`schemas/cicd.meta.yaml`), in contract order. The first match wins:

```json
{"taskRun": "itsm-bh5bn-verify-change", "task": "verify-change", "step": "verify",
 "knownFailure": {"id": "ItsmChangeNotApproved", "hint": "..."},
 "evidence": "error: change CHG0010035 for ... is in state '-5' with approval 'not requested' - not approved or scheduled. ...",
 "log": "archived"}
```

`knownFailure` is `null` when nothing matched, and `evidence` is then the step's last 15 lines. `log`
is `missing` when Results stored no log (see [tekton-results.md](tekton-results.md#when-a-runs-logs-are-missing));
the condition message is still classified, which catches timeouts. A log Results can't serve fails
the call with 502, so "nothing matched" always means the log was read. The patterns compile when
the API starts; one that doesn't compile stops it. A new failure gets an id by adding it to
`knownFailures` and regenerating the contract.

## Evidence

`evidence` is Tower's supply-chain panel as an API: everything signed about one image, and whether
each signature still verifies against this cluster's own trust roots. It reads the image from GHCR
in the three places an attestation can live, in this order, and returns all of them:

1. the legacy tag `<repo>:sha256-<digest>.att`: Tekton Chains' SLSA provenance, one DSSE envelope
   per layer, with the certificate and the Rekor receipt in the layer's annotations;
2. OCI 1.1 referrers (GHCR's referrers-tag fallback, `<repo>:sha256-<digest>`): cosign 3's
   attestations (the SBOM, the API spec), each a complete sigstore bundle with an inclusion proof;
3. the signature tag `<repo>:sha256-<digest>.sig`: the image signature itself.

Each one is verified the way Tower's `@sigstore/verify` check did until phase 6 (2026-10-30; Tower now
shows this answer), with the same checks in the same order: the statement names this image's digest,
the signing certificate chains to the Fulcio root and was valid when Rekor logged the entry, the log entry's receipt is signed by Rekor's key (or, for
a bundle checked on its own, its Merkle inclusion proof reaches a checkpoint Rekor signed), the
entry records this signature over this content, and the signature verifies with the certificate's
key. Each receipt is re-read from Rekor by its log index first, so it is signed by Rekor's current
key; a different body at that index is `log-entry-mismatch` and never verifies. The signature tag
carries no receipt (Chains logs it without attaching one), so its entry is found among the entries
next to the attestations' and kept only if it records exactly this payload hash and signature.

One attestation is the exception: the Flight promotion attestation (predicate
`https://hangar.io/attestations/promotion/v1`, [registries.md](registries.md)) on an image the
promoter copied to Flight. The promoter workflow signs it keyless on **public Sigstore**, not on
this cluster's Fulcio, so it is verified the way an upper cluster's admission does:

- against the Sigstore public-good trusted root built into glidepath-api (TUF target
  `trusted_root.json`, sha256 `6494e21e…`, the same bytes Tower embedded until phase 6), so the check is offline;
- with everything that root requires: the certificate chains to public Fulcio, carries an SCT from a
  trusted CT log, is dated by Rekor's receipt or the RFC 3161 timestamp, and the entry's inclusion
  proof reaches a checkpoint public Rekor signed;
- and only for the exact promoter identity: SAN
  `https://github.com/<promoterRepo>/.github/workflows/promote.yaml@refs/heads/main` (anchored, so
  no other branch, repository or workflow) and Fulcio issuer
  `https://token.actions.githubusercontent.com`.

Its log index belongs to public Rekor, so it is never looked up in this cluster's Rekor, and its
`transparencyLog` carries no `logId`; `logSource` is `embedded`. The promoter repository is
`api.promoterRepo` (default: `promoter.dispatchRepo`, the repository the promote pipeline already
dispatches). With neither set, promotion attestations come back unverified with
`no promoter configured`.

Act on `verified` and `verificationCode` (`verified`, `no-log-entry`, `log-entry-mismatch`,
`stale-receipt`, `digest-mismatch`, `signature-invalid`, `trust-root-unavailable`, `incomplete`).
`verificationError` is the verifier's own message, kept identical to what Tower's own check said (Tower shows
it); display it, don't parse it. The certificate's identity is shown, not checked against the
release gate's identity policy: that is the gate's job (`verify-image-provenance`).

Where the inputs come from:

| Input | Source | Kept |
|---|---|---|
| The image, its manifests and blobs | GHCR, with a pull token for that one repository | per request |
| The GHCR credential | the app's own `registry-credentials` Secret (dockerconfigjson, `auths["ghcr.io"]`) in its `-cicd` namespace; for a Flight image (`ghcr.io/<promoter repository owner>/...`), the Flight registry's read credential `flight-registry-read` in the catalog namespace (`FLIGHT_PULL_SECRET`, set when the chart's promoter is on) | per request |
| Fulcio root | ConfigMap `fulcio-root-ca` (`cert.pem`) in `platform-catalog` | 10 minutes |
| Rekor's public key | `rekor-server.rekor-system` `/api/v1/log/publicKey` | 10 minutes |
| Rekor entries | `rekor-server.rekor-system` `/api/v1/log/entries?logIndex=` (GET only) | per request |
| Public Sigstore root (promotion attestations only) | built into the binary; refresh it when Sigstore rotates a key (`cosign initialize`, then `~/.sigstore/root/tuf-repo-cdn.sigstore.dev/targets/trusted_root.json`) | for the build |

The registry credential is read for each request and used only for GHCR's token exchange
(`/token?scope=repository:<repo>:pull`). It is never cached, logged, returned, or put in an error;
a refused exchange reports GHCR's status code, never its body. The pull token GHCR returns is not
cached either. A missing Secret, or one without a `ghcr.io` entry, is an anonymous exchange, which
only public packages allow. The chart grants glidepath-api `get` on Secrets named
`registry-credentials`, and on the one Secret `flight-registry-read` in the catalog namespace (Role
`glidepath-api-flight-read`), and nothing else among Secrets. An app's `registry-credentials` is the
Ground owner's, which the Flight registry refuses (403) once that owner has no access to the Flight
account (2026-10-30), hence the separate Flight credential; the Fulcio ConfigMap is readable by every
ServiceAccount already (`templates/sigstore/fulcio-root-configmap.yaml`).

A Fulcio root that can't be read doesn't fail the call: every attestation comes back unverified with
`trust-root-unavailable`. A Rekor key that can't be read is softer still: verification runs without
the log and fails with `no-log-entry`, since nothing then shows the ten-minute certificate was valid
when it was used. Only `ghcr.io/...` images are accepted (`GP-API-400`). Tower's identity carries
`get evidence` through `glidepath-api-reader` like every other read; whoever can read an app's
evidence can ask about any image that app's credential can pull.

## Tests

`tests` lists the app's Testkube executions (every run Glidepath tagged `app=<app>`, newest first, up
to `limit`, default 50, at most 200) from `testkube-api-server.testkube:8088` in the cluster. Testkube's
list returns summaries only, so each run is read in full, four at a time; a run whose full read fails
is shown from its summary. A run the agent reported `aborted` while every step passed is counted as
`passed` and says so in `statusNote` (a known race on short runs). `tests/{id}/report` returns the
JUnit report the check-ride templates leave (`data/artifacts/junit.xml`), and only for a run tagged
with this app (Tower's own route, before phase 6, didn't check that).

## Events

`GET /v1/events` streams the CDEvents Glidepath's pipelines and the release relay send to the shared broker
(`cdevents-broker`, [chaining.md](chaining.md)): builds, tests, deploys, releases, promotion-ready, pipeline runs
started and finished. Each is one server-sent event:

```text
id: 1761742812345678-3f2a9c01b7de
data: {"id":"1761742812345678-3f2a9c01b7de","app":"gate-api","routingKey":"gate-api.pipelinerun.finished","receivedAt":"2026-10-29T12:00:12.345678Z","event":{...the CDEvent...}}
```

- `app` is the app the sender's verified identity speaks for; `event` is the CDEvent exactly as sent.
- `routingKey` is `<app>.<subject>.<predicate>` from the CDEvent type, lower case. It has AMQP topic semantics, so
  `gate-api.pipelinerun.*` or `*.release.#` select events the way Autopilot's event triggers do
  (`autopilot.triggers.amqp_topic_match`).
- `app=` keeps one app's events, `type=` a CDEvent type prefix (`dev.cdevents.pipelinerun.`).
- A comment line (`: ping`) every 15 s keeps an idle stream open through proxies, including the API server's
  service proxy. A replica serves at most 100 streams (`api.events.maxStreams`); one more is `GP-API-503`.

**Resume.** Ids are the first receiving replica's receive time (unix microseconds) and a hash of the event's
`context.source` and `context.id`, so they mean the same on every replica. Reconnect with `Last-Event-ID` (what an
EventSource sends by itself) or `?since=<id>` and the replica first replays what its buffer holds after that id, plus
anything received up to 10 s before it: replicas add each other's events slightly out of order, and replaying a
little more is how a resume misses nothing. A subscriber dedupes by `id`. `?since=` also takes an RFC 3339 time. A
client that falls 256 events behind has its stream ended; it reconnects with `Last-Event-ID`.

**Best-effort, not durable.** Each replica keeps the last 2000 events, none older than 24 h (`api.events.maxEvents`,
`api.events.maxAge`), in memory. A replica that starts copies its peers' buffers, so a rolling deploy keeps them, but
when every replica restarts at once the buffer is empty, and a resume from before what the buffer holds silently
starts at its oldest event. For history, read runs and release records; the stream is for reacting.

`GET /v1/events/recent` answers the same filters from the buffer as JSON (`{"events":[...]}`, oldest first, the
newest `limit`, default 100): for tests, agents, and callers that poll with `since=` instead of holding a stream.

**Who may read events.** `list` on `events.glidepath.hangar.io` (one verb for both routes; `watch` is not used). With
`app=` it is checked in that app's `-cicd` namespace like every other read; without `app=` it is checked
cluster-wide, so a caller with only per-app access must pass `app=` (`GP-AUTHZ-001` says so). `glidepath-api-reader`
includes `events`, so `api.readers` can read the stream.

**Why SSE and not AMQP.** The Glidepath API spec's phase 5 says "AMQP topics for Autopilot". The platform runs no
RabbitMQ for Glidepath, and adding one for a single subscriber costs more than it buys, so the API serves SSE with
resume instead. `routingKey` keeps the topic semantics, so an AMQP bridge (stream in, publish with that key) can be
added later without any subscriber changing what it matches. [ADR-0030](adr/0030-durable-event-fan-out-over-amqp.md) proposes that bridge.

### How events get in

```
pipeline / glidepath-relay --POST--> el-cdevents-broker (EventListener, every Trigger in every namespace)
                                         |
                                         +-- app Triggers: cdevents-broker-auth, then their CEL filters
                                         +-- Trigger glidepath-api-events (platform-system)
                                               |  ClusterInterceptor glidepath-api-events
                                               v
                                   glidepath-api /internal/events/tap   (always continue: false)
                                               |  re-verify, store, forward
                                               v
                                   the other replicas /internal/events/peer
```

The tap is a Trigger in `platform-system` whose only interceptor is `glidepath-api-events` (glidepath-api's
`/internal/events/tap`). The interceptor always answers `continue: false`, so the Trigger never creates anything
(its TriggerTemplate exists only because a Trigger must name one, and the broker's ServiceAccount couldn't create
its ConfigMap anyway).

**The tap trusts nobody.** Anything in the cluster can POST to `glidepath-api:8080`, so the tap never assumes the
broker or `cdevents-broker-auth` ran. It re-checks each event's `Authorization` header the way
`cdevents-broker-auth` and the app Triggers' filters do together:

- a TokenReview for the broker's audience (`cdevents-broker`; the audience in the interceptor request is ignored),
  and the identity must be a ServiceAccount;
- a pipeline's event (`context.source` `/glidepath/<namespace>/<run>`) must come from a ServiceAccount in that same
  namespace, an app's `<type>-<app>-cicd` namespace; that names the app, and a `subject.content.appName` that says
  otherwise is refused;
- only `glidepath-relay` (`system:serviceaccount:platform-system:glidepath-relay`) may speak for any app, as
  `release-outcome-trigger.yaml` allows: its event's `subject.content.appNamespace` must be the named app's `-cicd`
  namespace and the source's.

Anything else is dropped and logged (`events.tap drop` with the reason, type, source and event id; never a token or
a header). An event that passes is logged as `events.tap keep`.

**Fan-out.** The broker's interceptor call reaches one replica. That replica stores the event and posts it to every
other address in the `glidepath-api` Service's EndpointSlices (a Role in `platform-system`: `list` and `watch` on
`endpointslices`, nothing else), at `/internal/events/peer`, with a second projected token (audience
`glidepath-api-peer`). A replica accepts a peer call only when TokenReview says that token is
`system:serviceaccount:platform-system:glidepath-api` for that audience. Each replica dedupes by `context.source` +
`context.id`, so a retried send or a peer's copy is kept once.

```shell
# live, through the service proxy, as a reader
curl -N --cacert <ca> -H "Authorization: Bearer $TOKEN" -H "X-Glidepath-Authorization: Bearer $TOKEN" \
  "$APISERVER/api/v1/namespaces/platform-system/services/glidepath-api:8080/proxy/v1/events?app=gate-api"
kubectl logs -n platform-system deploy/glidepath-api | grep '"msg":"events.tap'
```

## Errors

Every refusal or failure is JSON with a stable `rule` and, where there is one, a `hint`:

| Rule | Status | Meaning |
|---|---|---|
| `GP-AUTH-001` | 401 | No bearer token |
| `GP-AUTH-002` | 401 | The cluster didn't accept the token, or a person's ID token failed verification (signature, issuer, audience, expiry, username) |
| `GP-AUTH-003` | 403 | On-behalf-of from a caller that isn't a delegate |
| `GP-AUTH-004` | 400 | A delegate's write must name the person (`X-Glidepath-On-Behalf-Of`) |
| `GP-AUTH-005` | 403 | A person signed in, but their GitHub login isn't in `api.oidc.allowedUsers` |
| `GP-AUTHZ-001` | 403 | Not allowed to read or write this in this app's namespace |
| `GP-API-400` | 400 | A malformed app name, pull request number or `head`, run id, chain id, test run id, PipelineRun name, environment or cluster name, `Idempotency-Key`, `dryRun` or write body, an image outside `ghcr.io`, an event `since` or `limit`, a live TaskRun, container or `pipelineRuns` name, or a container the pod doesn't have or that hasn't started |
| `GP-API-404` | 404 | No such app, run, PipelineRun, release record, test report or gitops pull request, or no stored change classification for that head |
| `GP-API-409` | 409 | The name a write's key derives is held by something that isn't that write's run; send a new key |
| `GP-API-422` | 422 | The write can't be done as asked: out of order, a Ground target, an ineligible rollback target, nothing recorded to promote, no TriggerTemplate, or the cluster refused it (an admission policy or glidepath-api's RBAC); or a change classification asked for a commit that is not one of the pull request's. The `hint` says what would work; don't retry as is |
| `GP-GV-403` | 403 | Gate verdicts: the caller is not the comment-pr pod of that run (gate-verdict), or the run-gates or plan pod of that gates- run (children, gate-plan), as an allowed task account of the app's namespace; or a child run that was not registered by its gates- run, was registered with another uid, or whose owner PaC did not start |
| `GP-GV-409` | 409 | Gate children: that child name is registered already with another uid or gate (a registration never changes) |
| `GP-GV-422` | 422 | Gate verdicts: the run is not a gate run of a pull request (no pull request or commit recorded, not a gitops repository, no gate name); children and gate-plan: not a PaC-started gates- run, a gate not in the matrix, or a child that is not that run's (uid, ownerReference) |
| `GP-LIVE-404` | 404 | The live TaskRun or its pod is gone (Tekton deleted the finished run), or the TaskRun has no pod yet; read the archived log |
| `GP-LOG-404` | 404 | The run exists, but Results archived no log for that TaskRun ([tekton-results.md](tekton-results.md#when-a-runs-logs-are-missing)) |
| `GP-API-503` | 503 | This replica already serves its maximum number of event streams (retry, or read `GET /v1/events/recent`) or live streams (poll `GET /v1/apps/{app}/live`) |
| `GP-API-502` | 502 | A source failed (the API server, Tekton Results, GHCR, Rekor, Testkube, GitHub or the token broker); retry |

## Audit

Every call writes one JSON line to the pod's stdout: `op`, `tier`, `app`, `caller`, `onBehalfOf`,
`decision` (`allow` or `deny`), `status`, `ms`, and the error if there was one. A write adds `name` (the
run in the path) and `dryRun`; a re-run adds `idempotencyKeySha256` (the first 12 hex characters of
the hash in the run's annotation, never the key), `created` and `replayed`; a cancel adds `result`
(`cancelled`, `already-cancelled`, `already-finished`). A promote adds `env`, `cluster`, `idempotencyKeySha256`,
`mode`, `created`, `replayed` and `prUrl`; a rollback `env`, `cluster`, `idempotencyKeySha256`, `target`,
`replaces`, `created`, `replayed` and `prUrl`; a validation `valid`, `errors`, `changes`, `agent` and `base` (the
short sha). No GitHub token is ever in an audit line. An event stream writes its
audit line when it ends, so its `ms` is how long it was open.

```shell
kubectl logs -n platform-system deploy/glidepath-api | grep '"msg":"audit"'
```
A call whose caller went away before it answered (Tower aborting a poll, a viewer closing the tab) is recorded with
`status` 499 and is not answered: until 2026-10-31 it read as a 502.

## Observability

Each replica serves Prometheus metrics on its `metrics` port (9090, `METRICS_LISTEN`), with no token and nothing
else on that listener, so a scrape never reaches a `/v1` route. The chart's ServiceMonitor `glidepath-api` scrapes
it every 30 s.

| Metric | Labels | What it counts |
| --- | --- | --- |
| `glidepath_api_requests_total` | `op`, `tier`, `code`, `decision` | Calls answered, labelled as the audit line is. `op` is the contract's operationId. |
| `glidepath_api_request_duration_seconds` | `op`, `tier` | Time to answer a non-streaming call. Live and event streams are counted but not timed. |
| `glidepath_api_in_flight_requests` | `op` | Calls being answered now. For `streamLiveRuns` and `streamEvents`, the open streams. |
| `glidepath_api_live_watches` | | Namespaces the replica's live hub polls. |
| `glidepath_api_event_streams` | | Event streams the replica serves. |
| `glidepath_api_contract_info` | `contract_version` | Always 1: the contract the replica serves. |

The Go runtime and process metrics are on the same endpoint.

### Dashboard

Grafana's **Glidepath API - Health & SLOs** (uid `glidepath-api`,
`charts/glidepath-control-plane/files/dashboards/glidepath-api.json`) shows:
- both SLOs over 30 days, their error budget left, burn rates against Sloth's alert thresholds, and the alerts now;
- requests by operation and status, 5xx ratio, denials and writes;
- latency percentiles and the share within 2.5 s per operation;
- live and event streams per replica against their limits;
- Tower's calls as Tower measures them (prod Backstage's span metrics, through Thanos), beside glidepath-api's own
  latency, so the gap is the cross-cluster path;
- traces of Tower's calls and of failed or slow calls (Tempo);
- what glidepath-api calls, from its child spans, and the Go runtime.

PipelineRuns are on **CI/CD Platform - Pipelines Overview**: Tekton's run and task metrics, runs waiting on
resolution, pod start latency, and the pipelines' traces (failed stages, stages over 10 minutes).

### SLOs

Where Sloth is installed, the chart renders the PrometheusServiceLevel `glidepath-api` with two SLOs over 30 days.
Sloth turns it into recording rules and multi-window burn-rate alerts: a page at `severity: critical` and a ticket at
`severity: warning`.

| SLO | Objective (`api.slo`) | Good event |
| --- | --- | --- |
| `availability` | 99.5% | A call that did not answer 5xx. |
| `latency` | 95% | A non-streaming call answered within 2.5 s. |

A 499 counts against neither. A 5xx caused by something the API reads (the API server, Tekton Results, GitHub through
the broker, the validator sidecar) counts against availability: the caller saw the API fail.

The latency SLO starts out burning on hangar-dev. On 2026-10-31, about 9% of `listLiveRuns` calls took longer than
2.5 s, because the cluster's API server answered TaskRun lists slowly. That is a burn rate near 1.8, enough for the
ticket alert. The objective was not loosened to hide it.

### Alerts

The PrometheusRule `glidepath-api-alerts` holds the alerts an SLO cannot raise. Sloth writes the SLOs' own rules to
the PrometheusRule `glidepath-api`. Every rule carries
`release: kube-prometheus-stack`, the cluster Prometheus's rule selector.

| Alert | Fires when |
| --- | --- |
| `GlidepathApiDown` | No replica has been scraped for 5 minutes. No SLO burns while nothing is scraped. |
| `GlidepathApiReplicaDown` | Fewer than `api.replicas` replicas have been scraped for 15 minutes. |
| `GlidepathApiLiveStreamsNearLimit` | A replica has served at least 90% of `api.liveMaxStreams` live streams for 10 minutes. A full replica answers 503 and Tower polls instead. |
| `GlidepathApiEventStreamsNearLimit` | The same, for event streams and `api.events.maxStreams`. |

```shell
# the SLIs, in the cluster's Prometheus
sum by (code) (rate(glidepath_api_requests_total[5m]))
histogram_quantile(0.9, sum by (le, op) (rate(glidepath_api_request_duration_seconds_bucket[5m])))
```

### Traces

Each call is a span named for its operation (`whoami`, `listLiveRuns`, `promoteEnvironment`, ...), with the
attributes `glidepath.op`, `glidepath.tier`, `glidepath.app`, `glidepath.decision`, `glidepath.caller` and
`glidepath.on_behalf_of`. A caller that sends a W3C `traceparent` gets its trace joined. The calls the API makes for it
are child spans: the API server, Tekton Results, Testkube, Rekor, the broker, GitHub and the validator sidecar. A
5xx marks the span as an error; a 4xx records the error without marking it.

The background work is not traced: the live hub's polls and the cache warmers would start a root trace every few
seconds. The probes (`/healthz`, `/readyz`) are not traced either.

Every answer carries the trace id in `X-Glidepath-Trace-Id`, and the audit line carries it as `traceId`. Look a trace
up in Grafana's Tempo datasource by that id.

The chart sends spans over OTLP/HTTP to `api.tracing.otlpEndpoint`, the cluster's OpenTelemetry collector by default,
which exports them to Tempo. `api.tracing.sampleRatio` (default 1) samples the traces the API starts. A caller's
sampling decision is always followed. An empty `otlpEndpoint` exports nothing, and the `traceparent` is still passed
on to the calls the API makes.

Tower's calls join Tower's own traces. On hangar-prod Backstage runs the OpenTelemetry Node.js auto-instrumentation,
which sends each call's `traceparent`, so a Tower call's spans are in hangar-prod's Tempo and glidepath-api's are in
hangar-dev's, under one trace id. A failed call's warning in Tower's log ends with `(trace <id>)`. That id is the
audit line's `traceId`.

## A release's rollout duration

`GET /v1/apps/{app}/releases/{chainId}` (and each item of the list) carries `duration`, Argo Rollouts 1.11's
`status.duration` for the release as the relay stored it:

```json
"duration": {"startedAt": "2026-12-23T10:00:00Z", "finishedAt": "2026-12-23T10:05:30Z",
             "manualPauseSeconds": 90, "completionStatus": "Successful"}
```

The property is always present. It is `null` when no fact has carried a duration (a cluster on Argo Rollouts 1.10 or
older, or an apron fact template that does not send it yet), and each field is `null` on its own when the controller has
not reported it; `manualPauseSeconds: 0` means a reported zero, never "unknown". `completionStatus` can be set before
`finishedAt` (the controller classifies the outcome while the attempt is still ending), so `finishedAt` is the terminal
signal. Progression time, the time spent progressing and not waiting for a person, is `finishedAt - startedAt -
manualPauseSeconds`. The same four values travel on the release's CDEvents as `subject.content.duration`
([ADR-0021](adr/0021-rollout-facts-and-release-record.md#rollout-duration-ro-5a)). The `data` map also carries them as the
`duration*` keys of the [release record](release-state.md).

## Joining a release to its clearance

`GET /v1/apps/{app}/releases/{chainId}` (and each item of the list) carries `clearance: {id, tree}` once the
`clearance-gate` check has registered the release's PR with Clearance: `id` is the change id, `tree` the manifest-tree
digest it was registered for. Nothing guesses the join from a PR number or a commit. The chain, by id:

1. the release PR registers the change: `clearanceId` and `clearanceTree` are written into `release-tracking-<chainId>`;
2. Clearance's `GET /v1/clearances/{id}` shows the change, its `outcome` (`release.id`, applied, matched, the
   `deploy.outcome` record's seq and hash) and its `attestation` (digest, Rekor log index);
3. the outcome and the attestation carry the same `release.id`, which is the record's `releaseId`
   (`<chainId>:<cluster>/<env>`), so the join also closes from Clearance's side.

`clearance` is absent for a release to an unprotected environment, and for a record written before the gate ran. See
Clearance's `docs/gate.md` ("The release-record join") for the other half.
