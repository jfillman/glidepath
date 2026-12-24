# Release guardrails: adding and removing a gate

The release stage's governance checks (release.md) are the platform's release
**guardrails** - independent, required GitHub Checks on every gitops-repo release PR.
This doc covers the mechanism that makes a gate a one-file (or two-file) addition rather
than a change scattered across half a dozen places, and the checklist for actually doing
that. See [governance-stubs.md](governance-stubs.md) for how a stub stays honestly a
stub, and [ADR-0003](adr/0003-governance-stubs.md) for why stubs are structurally loud
rather than a silent `exit 0` - this doc is the "how to add one" companion to that
decision, not a new one.

## The single source of truth

`charts/glidepath-catalog/values.yaml`'s `releaseGuardrails` list is the canonical
registry of every gate enforced on a release PR - `name`, a human `description`,
`status` (`real` or `stub`, cosmetic only - see below), `class` (`content`, `process`,
`integrity`, `approval`), optional `targets`, and `required` (default `true`; see
"Required and advisory gates" below). The chart resolves the list once
(`_helpers.tpl`, `glidepath-catalog.guardrails`: `required` defaulted, a cluster's
`releaseGuardrailOverrides` applied) and every consumer renders off that instead of
hardcoding the gate list (a gate advisory for one app only, `releaseGuardrailOverridesByApp`, is
applied on top at runtime - "One app only" below):

- the gate Pipelines (`sast-check`, `image-scan-check`, `sbom-check`, `qa-check`,
  `values-check`) - whether the hard task renders at all;
- `catalog/tasks/detect-bypass-merge.yaml` - the break-glass Slack alert's "did every
  required check actually pass" loop;
- `catalog/tasks/release-log-emit.yaml` - every gate's conclusion in the release log,
  `bypass` from the required ones;
- `catalog/tasks/wait-for-release-guardrails.yaml` - the sibling set a shape-B gate waits on;
- `catalog/tasks/open-release-pr.yaml` - the release PR body's governance-checks table;
- `hack/apply-guardrail-ruleset.sh` - the GitHub ruleset's required status checks (offline,
  with `-f` for a cluster's values).

Everything else about a gate - which Pipeline it runs, what it actually checks, whether
it posts a PR comment - is standard Tekton/PaC config, not driven by this list. Adding a
name to `releaseGuardrails` **alone does nothing**; the gate exists once its own
`.tekton/pull-request-<name>.yaml` onboarding template and Pipeline exist too (below).
Branch protection (which checks are actually *required* to merge) is a separate, manual
GitHub setting - see "Branch protection" below.

## Two shapes, depending on what the gate needs

**A. Independent stub or real check (the common case)** - most gates (sast, image-scan,
provenance, sbom, itsm, qa, policy-validation) run in parallel off the same PR
webhook, with no dependency on each other's outcome. (`itsm`, since 2026-10-19, is a third shape:
its Pipeline `itsm-check` renders as the stub while the catalog names no change tool and as the real
gate once `itsm.provider` is set, so the onboarding template never changes, see
[change-management.md](change-management.md).)

- **Stub, fully generic (least effort)**: add one onboarding template file,
  `charts/glidepath-app/files/onboarding-templates/gitops-repo/pull-request-<name>.yaml`,
  pointing at the existing shared `governance-check` Pipeline with `gate-name: <name>`
  (`pull-request-policy-validation.yaml` before 2026-10-26, in git history, is the
  shape). That Pipeline already calls `governance-gate-stub` (loud "no real check
  implemented yet" logging + a `governance.stub=true` span + a `"stub"` result, never a
  silent pass) and posts a PR comment. **No new Pipeline or Task needed** - this is the
  whole change, plus the registry entry above. Good default when the gate's eventual
  real shape isn't known yet.
- **Stub, dedicated (scaffolded for graduation)**: if you already know roughly what the
  gate will eventually need to check, give it its own Pipeline+Task *now*, still calling
  `governance-stub` under the hood. `qa` was built this way and graduated on 2026-10-19:
  `qa-check.yaml`/`qa-gate.yaml` now show the real shape, and git history (before that
  date) the scaffold. Same honest stub behavior and `status: stub` as the fully-generic
  case (this is NOT the "Real" case below - no stub marking gets removed), but graduating
  later is then a swap of the Task's own step body, instead of writing a new
  Pipeline+Task and repointing the onboarding template all at once.
- **Real**: once real logic exists, give the gate its own dedicated Pipeline if it
  doesn't already have one (see `sbom-check.yaml` for the shape: one or more real Tasks,
  a `finally: comment-pr` block identical to every other gate's), and repoint that
  gate's onboarding template file at it instead of `governance-check`. Flip its
  `releaseGuardrails` entry to `status: real`. Nothing about the onboarding template
  file's *shape* changes, only the `pipelineRef` name and dropping `gate-name` (see
  `pull-request-sbom.yaml` vs. this doc's stub example for the before/after). If the
  gate was already scaffolded dedicated-stub-style, this step shrinks further: just
  replace the Task's stub step with real logic, keeping its name/params/results
  contract the same - no Pipeline or onboarding-template change at all.
  `policy-validation` graduated this way from the generic stub on 2026-10-26 (ADR-0028):
  its own `policy-validation-check` Pipeline and `policy-validation-gate` Task, `class:
  integrity` like `values` (so no rollback-advisory copy), see
  [policy-validation.md](policy-validation.md).

**B. A gate that depends on the others (none today)** - Tekton has no cross-PipelineRun
`runAfter` (every gate is its own independently PaC-triggered PipelineRun off the same
webhook, run in parallel - see `governance-check.yaml`'s own header), so a gate that must
run *after every other gate succeeds* needs its own dedicated Pipeline that waits for the
rest. `catalog/tasks/wait-for-release-guardrails.yaml` does that by polling the GitHub
Checks API (Helm-rendered off `releaseGuardrails`, minus the gate named in `self-gate`).
`image-promotion` was the one such gate until 2026-10-09, when it was retired as a stub
check ([ADR-0025](adr/0025-retire-image-promotion-stub-check.md): it could not block a
merge on this GitHub plan, its result was the AND of its siblings, and there is no upper
registry to promote into). That ADR also records how a real promotion should be ordered:
event-driven fan-in on the release record rather than a polling pod. It came back that way with the Flight registry
([ADR-0029](adr/0029-ground-and-flight-registries.md) phase 3, [registries.md](registries.md#the-fan-in-phase-3)):
with catalog `promotion.enabled`, `image-promotion` is a required entry of the effective registry (not of
`releaseGuardrails`, and no `.tekton` file), started by the last gate's `finally` instead of a waiting Pipeline.

## Timeouts: always split `tasks`/`finally`, never a single `pipeline` budget alone

With `pipelinesAsCode.concurrencyLimit` set, gate runs wait in a queue as pending PipelineRuns and Tekton starts every
timeout when the run starts, so time spent queued does not use these budgets
([pipeline-performance.md](pipeline-performance.md#queueing-gate-runs)).

**Found live 2026-08-23**: every onboarding template originally set only
`timeouts.pipeline` (e.g. `10m`) - a single shared budget for the real check tasks *and*
the `finally: comment-pr` step that reports the outcome. A check that ran merely slow
(not wrong) could burn the whole budget, leaving `comment-pr` no time to even start -
confirmed live: its pod sat `Pending`/`"containers with incomplete status"` for minutes,
then got `TaskRunCancelled` the instant the PipelineRun's own timeout hit, so the PR
never got a comment even though the underlying check itself had already produced a real
(if slow, or in one case never-finished) result.

Every onboarding template now sets `timeouts.tasks` and `timeouts.finally` explicitly
(not just `pipeline`) so `finally`/`comment-pr` always gets its own reserved window,
regardless of how long the real check tasks take:

```yaml
timeouts:
  tasks: "14m"     # the check task(s) AND the finally block - see below
  finally: "4m"    # reserved, separate budget for comment-pr - never starved
  pipeline: "18m"  # must be >= tasks + finally
```

**`tasks` must cover `finally` too (found live 2026-10-29).** Tekton (v1.15) checks `timeouts.tasks`
against the time since the run *started*, including the time `finally` takes, when it computes the
final status. A run whose tasks all succeeded inside the budget still ends `PipelineRunTimeout`, its
check run red, when its `finally` finishes past `startTime + tasks` (`sbom-rntvj` on
gitops-backstage#159: every task and `comment-pr` succeeded, message "tasks failed to finish within
8m0s"). So size `tasks` as what the check needs **plus** the `finally` budget, and `pipeline` as
`tasks + finally`. The 2026-10-29 defaults: 14m/4m/18m (sast, sbom, itsm, qa, api-compat,
policy-validation), 19m/4m/23m (image-scan), 17m/4m/21m (provenance), 12m/4m/16m (values), each the
old `tasks` plus 4m for `finally` plus 2m for a loaded cluster.

The rule is enforced in catalog CI (`hack/ci/build-exemption-cel`, the timeout lint): for every onboarding template that sets
`finally`, `tasks >= finally + 5m` (the check budget) and `pipeline >= tasks + finally`.

**App-repo checks follow the same rule (I-85, 2026-11-23).** `cicd-validate` ran `PipelineRunTimeout` (red) with its
check succeeded: `comment-pr` took 3m21s on a loaded cluster and ended past the old 5m `tasks`. cicd-validate is now
9m/4m/13m (check ~2.5m, rounded to 3m, + finally 4m + 2m headroom); agent-definitions and both agent-gates templates
are 11m/4m/15m (their old 5m check budget + 4m + 2m). `charts/glidepath-app/tests/onboarding_timeouts_test.py`
(app-chart-ci) fails if any onboarding template whose Pipeline has a `finally` omits one of the three or breaks
`tasks >= finally` and `pipeline >= tasks + finally`. Repos get the change by an onboarding resync.

A new gate's onboarding template must set all three, not just `pipeline` - copy the
pattern from `pull-request-sast.yaml` or, if the real check genuinely needs more room (see
`pull-request-image-scan.yaml` for why Trivy scans got more), size `tasks` to what the check
actually needs plus `finally`. A shape-B gate (one that waits on its siblings) is the exception: its
`tasks` must out-wait `wait-for-release-guardrails`' own timeout, which in turn must
out-wait the slowest sibling's PipelineRun timeout. `image-promotion` carried those
larger numbers until ADR-0025 retired it.

Already-onboarded gitops repos keep their old `.tekton` timeouts until their next onboarding
resync (a `cicd.yaml` push to the app repo).

With promotion on, the promotion fan-in never records a success the run will not keep: a green run
already past its `tasks` deadline goes into the gate ledger as a failure, and one within a minute of
it records nothing and does not ask ([registries.md](registries.md)).

## Required and advisory gates (`required`, 2026-10-19)

Every registry entry carries `required` (default `true`). A real gate with `required: false` is
**advisory**: its Pipeline renders only the `-advisory` copy of its check (`onError: continue`,
the same copy every content gate already runs on an eligible rollback, ADR-0021 decision 8), so
the check run is green whatever the check finds, and `comment-pr-check-result` posts what it
found with the "advisory until the gate is required" wording (`advisory-reason: not-required`).
Everything downstream agrees: `detect-bypass-merge` and `release-log-emit` do not count a merge
past it as a bypass, `wait-for-release-guardrails` does not wait on it, the release PR body's
table says "real, advisory", and `hack/apply-guardrail-ruleset.sh` leaves it out of the required
status checks. The gate still runs and still reports on every release PR: advisory is not off.

Two gates refuse it. `sast` and `provenance` are the image's integrity, and advising on them is
the "advises rather than enforces" weakness the SDLC review named; `required: false` on either
fails the chart render with a message naming the gate, so no cluster can ship such a catalog. A
stub ignores the field (its check is always green; it stays in every required set so a missing
check run is still noticed).

**Who sets it.** The default is the registry entry in this chart (a glidepath PR, platform
maintainers, CI runs `gate_required_test.sh`). One cluster changes it in its catalog Application
values through the `releaseGuardrailOverrides` map, never by restating `releaseGuardrails` (a
list is replaced whole on override, so a gate added upstream would silently vanish there):

```yaml
releaseGuardrailOverrides:
  qa: { required: true }
```

It is not in `cicd.yaml` and not a Tower setting: no app team or release approver can turn a
gate advisory for one release. On GitHub Free a failed check still cannot block a merge
(GATE-03), so `required: true` makes a bypass detectable (GATE-04), not impossible; re-run the
ruleset script after changing it so the required status checks match.

### Accepting individual findings (instead of the whole gate)

If only a few findings are the problem, accept those rather than turning the gate off: a `.trivyignore.yaml` on the gitops repo's
default branch, each entry with a statement and an `expired_at`. The gate lists what it accepted in its result. See
[image-scan-exceptions.md](image-scan-exceptions.md).

### One app only: `releaseGuardrailOverridesByApp` (2026-10-28)

Sometimes one app has a real, known finding that cannot be fixed yet and should not hold its
releases, while every other app keeps the gate required. The first case: `backstage`'s
`image-scan` fails on 85 HIGH Debian trixie base-package CVEs that have no fixed package, and with
promotion on ([registries.md](registries.md)) a red required gate means the release is never
promoted. The per-app map, in the same cluster catalog values as the per-cluster one:

```yaml
releaseGuardrailOverridesByApp:
  backstage:                          # the <app> of gitops-<app>
    image-scan: { required: false }
```

**It still runs; it does not hold the release.** This is narrower than the per-cluster form. The
gate Pipelines pick their hard or advisory variant at render time, once per cluster, so for
`backstage` `image-scan` still runs as the hard check and posts its real verdict: red stays red
on the PR, because the findings are real. What changes is everything that decides at runtime,
for a known app, whether the release may go ahead. Each of these skips a gate that is advisory
for the app it is looking at:

- the promotion fan-in (`comment-pr-check-result`, `promotion-ready` step): does not wait for it,
  and still asks for promotion when that gate itself finishes last and red;
- `promote` PROM-03: does not refuse on it (the promotion attestation's `gates` snapshot leaves it
  out, as it leaves out every advisory gate);
- `detect-bypass-merge`: a merge past it is not a bypass;
- `release-log-emit`: records its real conclusion, but it does not set `bypass`;
- `wait-for-release-guardrails`: does not wait on it;
- `open-release-pr`: the PR body's table says "real, advisory for <app>" on that app's PRs;
- `hack/apply-guardrail-ruleset.sh`: leaves it out of `OWNER/gitops-<app>`'s required status
  checks (with `-f` for the cluster's values), and keeps it for every other repo.

The app is read from the gitops repository's name (`gitops-<app>`; `open-release-pr` uses its
`app-name`, which names that repository). A repository not named that way gets no per-app
exemption.

**Refusals** (the chart render fails, `_helpers.tpl` `glidepath-catalog.advisoryGatesByApp`):
`sast` and `provenance`, as above; `image-promotion` (the Flight copy is what the release
deploys); a gate that is not in `releaseGuardrails`; an app key that is not a plain
`gitops-<app>` name (lowercase letters, digits, dashes); and anything but `required: false` - a
per-app entry can make a gate advisory for that app, never stricter than its cluster.

Who sets it is the same as for the per-cluster map: a platform admin, in the cluster's catalog
Application values. It is not in `cicd.yaml` and not a Tower setting. Treat an entry as a dated
exception with a reason next to it, and remove it once the finding is fixed.

`itsm` is required by default once a change tool is configured; a cluster that wants to ease into
change management sets it advisory the same way. Today `qa` and `api-compat` ([api-compat.md](api-compat.md)) are the advisory gates; `qa` is report-only while every app gets its check ride
([testing.md](testing.md)); flip it once every app with a Flight environment has
`apps/<app>/check-ride.yaml` in the check-rides repository and a `role: check-ride` test step.

## Change kinds (CG-2, 2026-11-23; the gates read it since CG-3)

Every registry entry also says what the gate does for each **kind of change**: `run`, `advisory` or `n/a` (not
applicable). glidepath-api classifies each PR head from its diff, never from the branch name or the PR text
(`POST /v1/apps/{app}/pulls/{n}/classification`, `api/internal/changekind`), as one of:

| Kind | When |
|---|---|
| `image-release` | an image reference in a deployable file changes (and it is not an eligible rollback); also the answer whenever the classifier is in doubt |
| `rollback` | every image change returns a `<cluster>/<env>` release image to an eligible earlier one (ADR-0021: one of the last five healthy releases) |
| `config` | deployable files change and no image reference does (removing or moving an image is `config`) |
| `no-op` | nothing deployable changes (comments, key order, `.tekton/`, `releases/`, docs) |

**How a gate uses it (CG-3).** Each gate Pipeline's first task runs the `classify` step
(`stepactions/classify-change.yaml`) before anything else: it asks glidepath-api for the PR head's classification (the first
gate to ask computes it; every other gate gets the same stored answer) and reads the gate's row of this matrix, rendered
into the step from the same registry the Pipelines are rendered from. Its result `applicability` (`run`, `advisory` or `n/a`)
drives the Pipeline's `when`s:

- `run`: the hard tasks run (`when: applicability in [run]`);
- `advisory`: the `-advisory` copies run (`onError: continue`), as on an eligible rollback before (this replaces the
  `rollback-eligible` `when`s; extract-promoted-image's `rollback-eligible` result stays one release for older readers);
- `n/a`: every other task is skipped and only a task named `not-applicable` runs, which prints why. The run is green, and
  PaC's task table in the check names `not-applicable` (the check keeps PaC's own `Success` title, spec Q2 (a)).

Where the step runs: inside the gate's existing first task, so no extra pod (`extract-promoted-image` for sast, image-scan,
sbom, api-compat and qa; the fetch phase of `validate-values`, `policy-validation-gate` and `clearance-gate`; `itsm-gate`).
provenance's two checks run in parallel, so it has a small first task of its own, `classify-change` (one extra pod). The
`itsm` stub (no change tool) is not classified: it judges nothing. `agent-gates` runs on every kind and has no step.

The step **fails closed**. If glidepath-api cannot be asked or does not answer (unreachable, an API older than 0.15.0, a
task account without the `classifications` grant, an answer for another head), the head is judged an image release
(`classification-source: fallback`, and the step's log says why): every gate runs as it did before change kinds. For the
content gates, extract-promoted-image's own rollback rule is the local fallback for an eligible rollback (advisory, as
before). A change whose images only a render can show (`renderCheck: required`: a chart pin, an own chart's template, a
remote kustomize base; a config change or a rollback) is judged as an image release too, until the render backstop of spec section 5.4
exists. A PR on a repository that is not the app's gitops repository (a cloud app's release pin PR, ADR-0020) is never
classified and keeps every gate (spec Q9).

The content gates also refuse a PR head that brings **more than one distinct new image** where they run (not where they
advise), naming the images (spec Q8): the image gates judge one image per pull request.

**What a PR shows.** A gate that is n/a posts no comment of its own (one it posted for an earlier head is edited to say n/a).
The n/a gates share one **Change classification** comment per PR (marker `<!-- glidepath:change-classification -->`): the
kind, the classification's reason, the n/a gates, and one line per Glidepath gate. Every gate of the head writes it from the
same frozen classification and the same matrix, so concurrent writers write the same text; it is written only for the PR's
current head and only while some gate is n/a or the comment already exists (an image release gets none). A head that
glidepath-api did not answer for marks an existing comment "unavailable at <head>", so an earlier head's answer never
stands for it. A gate that runs
keeps its own comment.

**What the ledger and the readers show (CG-4).** The gate ledger (`gate.<sha12>.<gate>` in the release record) records the
verdict **`n/a`** beside `success` and `failure` for a gate that did not apply, never `success`. Nothing takes the run's word
for it: the verdict is recorded as `n/a` only when the run's classify step, glidepath-api's own stored classification of the
head and the `release-guardrails` matrix (with the gate's narrowing) say the same; otherwise it is recorded as `failure`, reason
"classification mismatch" (a run cannot claim n/a for a gate that applies, nor after glidepath-api did not answer). Every reader that
decides from gate results reads the same classification (`GET`, never computing one) and the matrix, and shows n/a as n/a, never
as a pass; with no answer from glidepath-api nothing is n/a (the head is judged an image release):

| Reader | n/a |
|---|---|
| promotion fan-in (`comment-pr-check-result`) | an `n/a` ledger entry is satisfied; a PR whose kind is not `image-release` or `rollback` promotes nothing (registries.md) |
| `promote` PROM-03 | logs `gate=n/a`, and puts `n/a` in the promotion attestation's `gates` snapshot |
| `detect-bypass-merge` | a gate that is n/a for the merged head's kind is skipped and listed as n/a; a **missing** check for a gate that applies is still a bypass, and so is a red check of any gate |
| `release-log-emit` | conclusion `n/a` for that gate (`gate_<name>`), a `changeKind` field on the record; n/a never sets `bypass` |
| `wait-for-release-guardrails` | an n/a sibling is satisfied: not waited for when its check was never posted |
| release PR body (`open-release-pr`) | the Governance checks table has one column per change kind (what each gate does for it), the release's own kind marked |

Tower's Release Record and gate counts ("N passed, K n/a of M") are a Tower change (CG-7), not in the catalog.

**Triggers (CG-8).** Every gitops gate template (`OT/gitops-repo/pull-request-<gate>.yaml`) fires on **every pull request
to `main`**: `event == "pull_request" && target_branch == "main"`, the one expression all eleven carry (a catalog CI test,
`hack/ci/build-exemption-cel`, asserts they are identical and that it starts for `release-record-*`, `.tekton/`-only,
`releases/`-only and docs-only PRs). Nothing about the branch or the files is judged in the trigger: the classifier decides
what each gate does, and a PR that changes nothing deployable (an onboarding resync, a Release Record, a README edit) comes
out `no-op`, so every gate but `agent-gates` reports n/a and the PR can merge under an enforced ruleset. Cost: about 11 small
PipelineRuns per such PR, queued under `pipelinesAsCode.concurrencyLimit`. A release PR (an image release or a rollback)
runs exactly as before. Templates only reach an app's gitops repo after its next helm upgrade and a resync (see
`onboarding-mechanics.md`, "Resync through a PR").

**The class sets the defaults** (`_helpers.tpl` `glidepath-catalog.kindDefaults`, in the chart so no cluster can
redefine a class):

| Class | image-release | rollback | config | no-op |
|---|---|---|---|---|
| `content` (judges the image) | run | advisory (ADR-0021 decision 8) | n/a: no new image | n/a |
| `integrity`, `process`, `approval` (judge the change) | run | run | run | n/a |

An entry overrides them with `kinds: { <kind>: run|advisory|n/a }`. Today `agent-gates`, `agent-identity` and
`agent-scope` set `no-op: run` (they judge who opened the PR, and run on every PR), and the `image-promotion` entry
the chart adds with `promotion.enabled` sets `config: n/a` (a config change promotes nothing). `required` composes on
top as before: a gate whose row says `run` but which is `required: false` (per cluster) runs its advisory copy, so its
**effective** value is `advisory`. A per-app advisory gate (`releaseGuardrailOverridesByApp`) is not composed into
the matrix: it stays a runtime, per-app reading, as above.

The matrix with the chart defaults (`effective`, the `release-guardrails` ConfigMap):

| Gate | Class | image-release | rollback | config | no-op |
|---|---|---|---|---|---|
| `sast` | content | run (locked) | advisory | n/a | n/a |
| `image-scan` | content | run | advisory | n/a | n/a |
| `sbom` | content | run | advisory | n/a | n/a |
| `api-compat` | content | advisory (`required: false`) | advisory | n/a | n/a |
| `qa` | content | advisory (`required: false`) | advisory | n/a | n/a |
| `provenance` | integrity | run (locked) | run (never n/a) | run (never n/a): the config variant, the gitops PR's own signatures or reviews ([commit-signing.md](commit-signing.md#a-config-change-cg-5)) | n/a |
| `values` | integrity | run | run | run | n/a |
| `policy-validation` | integrity | run | run | run | n/a |
| `agent-gates` (or `agent-identity`, `agent-scope`) | integrity | run | run | run | run |
| `itsm` | process | run | run | run | n/a |
| `clearance-gate` | process | advisory (`required: false`) | advisory | advisory | n/a |
| `image-promotion` (with `promotion.enabled`) | integrity | run (locked) | run | n/a | n/a |

**Narrowing (`narrow`, CG-3).** A row can be narrower at runtime than a kind alone says. An entry's optional
`narrow: { <kind>: [<reason>...] }` turns its `run` for that kind into `n/a` when a fact of the classification holds. The
facts come from glidepath-api's classification, never from the PR's text, and a classification without the fact never
narrows (an answer stored by classifier `changekind 1`, before `fileClasses`, runs). The reasons
(`glidepath-catalog.narrowReasons`):

| Reason | Holds when |
|---|---|
| `no-values-file` | no environment of the change has a values, release or base file among its changed files (`envs[].fileClasses` has no `values`: a path ending in `values.yaml` or `release.yaml`, or in `/base.yaml`, the values gate's own trigger) |
| `unprotected-environment` (CG-6) | every environment of the change is known not to be protected (`envs[].protected` is `false` for each). glidepath-api does not store it: the classify step adds it from `cicd.yaml`'s `production` declaration through `files/lib/protection.sh`, only on a cluster with no Clearance, and only for an environment declared `production: false`. Anything unknown is protected ([change-management.md](change-management.md#a-config-change-cg-6)) |

The chart default narrows two rows: `values` has `narrow: { config: [no-values-file] }`, so a config change that only
edits raw manifests reports `values` as n/a; `itsm` has `narrow: { config: [unprotected-environment] }`, so a config change
needs a change request only for a protected environment (`protection.sh`; unknown counts as protected: with a Clearance on the
cluster, or no readable `cicd.yaml`, `itsm` runs). The ledger accepts the run's n/a for that reason on the strength of what
glidepath-api can check (a stored config classification, the matrix row), since the fact itself is the gate's to read. Narrowing only ever goes from `run` to `n/a`: a gate that is `advisory` for the kind (`required: false`) keeps
running its advisory copy.

**Locks.** The chart render fails, naming the gate, if a row would weaken an image release:

- no gate may be `n/a` for `image-release`;
- `sast`, `provenance` and `image-promotion` must be `run` (not `advisory`) for `image-release`;
- `provenance` cannot be `n/a` for `rollback` or `config`;
- an unknown kind, a value other than `run`, `advisory` or `n/a`, a `kinds` that is not a map, or an unknown `class`;
- `narrow` (CG-3): on `sast` or `provenance`; for `image-release`; for a kind whose row is not `run`; an unknown reason or an
  empty list; per cluster (`releaseGuardrailOverrides.<gate>.narrow`);
- a gate whose Pipeline has one path for its check (values, policy-validation, clearance-gate, itsm, provenance) with a row
  that runs for some kinds and advises for others, or that is `required` with a row that advises: run or advisory is fixed
  from `required` when that Pipeline (and its onboarding task names) is rendered.

**Who sets it.** Only the registry entry in this chart (a glidepath PR, reviewed, `gate_required_test.sh` in CI).
`releaseGuardrailOverrides.<gate>.kinds` fails the render: a cluster changes `required`, never what a gate judges.

**The `release-guardrails` ConfigMap.** The chart publishes the resolved registry as ConfigMap `release-guardrails`
in the catalog namespace (`platform-catalog`), key `matrix.json`, so glidepath-api and Tower read the table the gate
Pipelines were rendered from instead of restating it. The `rbac.readOnlyGroup` group (default `system:serviceaccounts`, every ServiceAccount) may `get` it, like
`release-signing-policy`; only Argo CD writes it.

```json
{"v": 1, "kinds": ["image-release", "rollback", "config", "no-op"], "values": ["run", "advisory", "n/a"],
 "gates": [{"name": "qa", "class": "content", "status": "real", "required": false,
            "kinds":     {"image-release": "run",      "rollback": "advisory", "config": "n/a", "no-op": "n/a"},
            "effective": {"image-release": "advisory", "rollback": "advisory", "config": "n/a", "no-op": "n/a"},
            "narrow": {}}],
 "narrowReasons": {"no-values-file": "no values, release or base file changed"},
 "advisoryByApp": {"backstage": ["image-scan"]}}
```

`kinds` is the registry row; `effective` composes `required`; `narrow` is the entry's narrowing (above); `targets` and `check` appear when the entry has them.
The gates are the cluster's effective registry (with Clearance's App, `agent-identity` and `agent-scope` replace
`agent-gates`; with promotion, `image-promotion` is added). In templates, `glidepath-catalog.applicability` (`dict
"root" . "gate" <gate> "kind" <kind>`) returns one effective value. The generated contract
([contract.md](contract.md)) carries each gate's `kinds` row too, from its own copy of the class defaults, which
`gate_required_test.sh` checks against the chart.

## Orchestrated mode (gate orchestration, GO-3)

> Status: the catalog ships the pieces (the Pipeline, three Tasks, the identity and the admission policies) and, since GO-4, glidepath-app
> ships the gitops template and the `gates.mode` value that starts them, and the ruleset script binds the checks to the platform App (GO-5). A cluster is on **fan-out** (one PaC PipelineRun per gate, the
> default, unchanged) until its setting says `orchestrated` and each repository's onboarding resync PR has merged
> ([Switching modes](#switching-modes-gatesmode)).

In fan-out mode a pull request starts one PipelineRun per gate (`sast-`, `sbom-`, ..., `clearance-gate-`), each classifying the
head again, each reporting through PaC's GitHub App, and `clearance-gate-` waiting for the others' check runs. In orchestrated mode
one PaC PipelineRun per pull request, `gates-`, runs the catalog Pipeline `gate-orchestrator`:

| Pipeline task | Task | Does |
|---|---|---|
| `plan` | `gate-orchestrator-plan` | classifies the head **once** (the `classify-change` StepAction, fail closed as ever: no answer is an image release); posts **every** gate's check run at once as the platform App; records the n/a gates in the gate ledger |
| `run-gates` | `gate-orchestrator-run-gates` | runs each applicable gate as a child PipelineRun of that gate's existing Pipeline, at most `parallelism` (default 3) at once, `clearance-gate` only after every other child has ended; keeps each check run current |
| `finalize` (finally) | `gate-orchestrator-finalize` | concludes any check run of this `gates-` run still open (`cancelled` when the head moved, else `failure`, with the reason), except the run's own `Glidepath / gates-`, which Pipelines-as-Code concludes, and cancels any child still unfinished |

The three names `plan`, `run-gates` and `gate-orchestrator-plan`/`-run-gates` are fixed: glidepath-api checks the calling pod's
labels against them ([api.md](api.md#orchestrated-gates-child-runs-and-the-gate-plan)).

**Check runs.** Names are exactly the fan-out names, `Glidepath / <gate>-`, so the ruleset, Tower, promotion and the ledger readers
change nothing. Each carries the `gates-` run's name as its `external_id`.

- A gate that is **n/a** for the change kind gets a completed `neutral` check titled `n/a: <change kind>`; no pod starts for it. The
  claim is sent to glidepath-api (`gate-plan`), which accepts it only when its own stored classification and the matrix agree;
  otherwise the check is `failure` ("n/a not accepted") and the plan task fails. A gate that runs gets a `queued` check, `in_progress`
  when its child starts, then the child's outcome: `success`, `failure`, `cancelled` or `timed_out`.
- With promotion on and a change that is **not an image release**, the plan also posts a completed neutral `Glidepath /
  image-promotion-` check, "n/a: not a release PR", once per head (S-1: nothing else would, and the required check would block a
  no-op PR).
- A no-op PR therefore ends with every check neutral and **no child run**.

**Child order (fixed).** For each gate, `run-gates` (1) creates the child PipelineRun **Pending** (`spec.status: PipelineRunPending`)
with an `ownerReference` to the `gates-` run, (2) registers it with glidepath-api (`POST .../children`: name, uid, gate), and
(3) only then starts it by clearing `spec.status`. A child that cannot be created, registered or started is never started (a registered-
less one is cancelled), and its check run is a `failure` with the reason; `run-gates` then exits non-zero. A red gate is not that: the
`gates-` run succeeds when the orchestration did, and the verdicts are in the check runs. There is no Tekton Pipelines-in-Pipelines
(alpha in the pinned Tekton, and its child would start before the registration).

**What the children are.** The gate's own Pipeline, unchanged, with what the fan-out template passes it: same parameters, same per-task
accounts (`render` as `source-runner`, `fetch`/`register` as `clearance-gate`, ...), same workspace and timeouts, run as `pipeline-runner`.
`tests/gate_orchestrator_test.py` compares the shapes (rendered by `glidepath-catalog.gateOrchestratorGates`) with the gitops
templates, so they cannot drift. Each child's own `comment-pr` finally task posts the PR comment and the verdict as it does today;
glidepath-api derives the pull request and commit from the **registered parent's** PaC labels, never from the child. The child still
runs its own classify step (the stored classification: one cheap read) rather than taking the plan's answer on trust: glidepath-api's
own check stays the authority, and no parameter lets a caller claim a classification.

**The `gates-` run's own check.** PaC reports the `gates-` PipelineRun itself as a check run named `<PaC application name> / gates-`
(`provider.GetCheckName`: the application name, then the PipelineRun's original name, which for `generateName: gates-` is `gates-`
with its dash), and it stays `in_progress` until `run-gates` ends. `clearance-gate` runs as a child inside that window, so both of its
readers leave that exact name out, under each name in `pacAppNames` and nothing wider: `clearance-gate-fetch`'s `wait-checks` (which
would otherwise wait for it until its limit and never end `complete`, so nothing would be registered) and the `ci` computed in
`clearance-gate`'s ingest step. A check that only starts with `gates-`, or carries another application name, is an ordinary check. No
other reader matches it: every other reader selects a gate's check by the exact name `<application> / <gate>-`, and `gates-` is not a gate.
Fan-out mode has no such check, and its behaviour is unchanged.

**Who reads a gate's check, and the n/a neutral.** In fan-out an n/a gate's own run is a green check. Here it is a completed `neutral`
check titled `n/a: <change kind>`, which every reader used to read as not satisfied. `glidepath-catalog.neutralOkJq` (promotion fan-in in
`comment-pr-check-result`, `wait-for-release-guardrails`, `promote`, `detect-bypass-merge`, `release-log-emit`) now reads a neutral as
`success` for a Glidepath gate only when its title starts with `n/a` **and** the gate is in `$na`: the gates glidepath-api's stored
classification of this head and the matrix make n/a (`na_lookup`'s `NA_GATES`, the evidence these readers already use for a missing or
green n/a check). An ordinary neutral, a neutral `n/a` of a gate that applies, and any neutral when glidepath-api did not answer, stay
not satisfied. glidepath-api itself reads no check runs: its ledger is what the plan's `gate-plan` call wrote. The promotion fan-in
reads the ledger entry (`n/a`) first and falls back to the check. The readers do not learn the platform App's id (the chart has no such
value), so the check is the classification, not the App.

**Advice text.** What a gate tells the reader to type depends on the mode, because `/retest <gate>-` starts something only where a PaC
template for that gate exists. A gate run that is a child of a `gates-` run carries the label `hangar.io/gates-run` (set by
`run-gates`); Tekton copies a PipelineRun's labels to its TaskRuns and pods, and the steps that print a command read the label through the
downward API (`GATES_RUN`, helper `glidepath-catalog.gatesRunEnv`). Fan-out: no label, and every text is exactly what it was
(`/retest clearance-gate-`, `/retest sast-`, ...). Orchestrated: the label is there, and the same texts say `/retest gates-`. That covers
`clearance-gate`'s register and report steps (the "other checks have not finished" and "holding" texts, and the jq-built source section),
and `comment-pr-check-result`: its "To retry" line, every gate's recommendation, the log excerpt it quotes, and the warnings of its
promotion and ledger steps (`retest_fix` rewrites any `/retest <gate>-` in a gate's own advice). `/retest gates-` re-runs only the gates
that are not already green. When every gate is green and a release's `image-promotion` is not, it runs one gate again
(clearance-gate), because a gate's last step is what asks for the promotion. The PR description `open-release-pr` writes and the promote
Pipeline's failure comment run outside a gate, so they look for `.tekton/pull-request-gates.yaml` on the gitops repository's default branch
instead. Not changed: the Task logs of `itsm-gate`, `api-compat-gate` and `qa-gate`, which run where the repository's mode is not known to
them; their comments are corrected on the way out by `comment-pr-check-result`, their raw logs are not.

**Retest.** Re-running `gates-` on the same head skips a gate when two things hold: glidepath-api's gate ledger says `success` for
it on that commit (`gate-plan`'s `headVerdicts`), and its **newest** check run **of the platform App** on that commit is a
completed `success`. The ledger is Glidepath's own record. The check run shows what the ledger cannot: a later run that was cancelled
or is still open records nothing there (another App's check of the same name does not count, and neither does an older green one under a newer check that
is red, cancelled or still open): its new check run is completed `success` ("Already green on this head") and no child is created. If
the ledger or the check runs cannot be read, or the check runs do not fit one page, the gate runs. A pull request without a release record
has no ledger, so every gate that applies runs again. `clearance-gate` is re-run unless every other gate was skipped, because its input is the
other gates' outcome. Per-gate `/retest <gate>-` does not exist in this mode.

**Superseded.** A run for a head that is no longer the pull request's posts nothing. A running `run-gates` reads the head every
30 seconds and, when it moved, cancels its children and concludes every open check `cancelled`; it does the same on SIGTERM (what a
cancelled `gates-` run sends) and, with `timed_out`, when its 105-minute budget ends. Cancelling the **older `gates-` run itself** is PaC's
(`cancel-in-progress`): `gate-orchestrator` cannot touch a run that is not a gate child.

**Identity and admission.** Everything runs as the ServiceAccount `gate-orchestrator`
(glidepath-app `identity/gate-orchestrator.yaml`): PipelineRuns `create/get/list/watch/patch` in its own namespace, plus the virtual
`classifications` `get/create` the classify step needs; no update, delete, taskruns, pods, ConfigMaps or Secrets. The control plane's policies
(`templates/admission/cicd-gate-children.yaml`, Deny from the start; [security.md](security.md#orchestrated-gates-the-gate-orchestrator-account))
bound it: a run it creates is a Pending child of a catalog gate Pipeline with one controlling `gates-` owner, run as `pipeline-runner`,
with no `glidepath.io/` annotation and no `pipelinesascode.tekton.dev/` key; an update by it changes only `spec.status` of a gate
child (start, or cancel); and no run, TaskRun or pod may name the account unless it is the PaC-started `gate-orchestrator` run
(or made by the Tekton controller for it).

**Tokens.** `plan` and `run-gates` mount a projected token for audience `glidepath-gate-orchestrator` (glidepath-api's two routes) and one for
`glidepath-promoter` (the broker's `gate-checks` purpose: `checks: write` and `pull_requests: read` on the app's own gitops repository,
[registries.md](registries.md#promoter-token-purposes)); `finalize` only the second. No pod gets `github-installation-token`.

**Reading a failure.** A red `Glidepath / <gate>-` check names the child run (`<gates-run>-<gate>-xxxxx`) in its summary:
`kubectl get pipelinerun <child>` and its TaskRuns as for any gate. A gate stuck `queued` means `run-gates` has not reached it (look at
its step log) or died: `finalize` closes it when the run ends.

## Switching modes (`gates.mode`)

`gates.mode` is a cluster setting (glidepath-app values `gates.mode`, `gates.parallelism`; the control plane forwards its own `gates`
values to every app, Apron sets them from `cluster.yaml`). `fanout` is the default; any other value than `fanout` or `orchestrated` fails the
render. `gates.parallelism` (1 to 99, default 3) becomes the `parallelism` parameter of the `gates-` run and so of the `gate-orchestrator`
Pipeline. `cicd.yaml` cannot carry either (the schema refuses the key).

**The files.** Fan-out delivers `.tekton/pull-request-<gate>.yaml` for the eleven gates (`sast`, `image-scan`, `provenance`, `sbom`, `values`,
`itsm`, `api-compat`, `qa`, `policy-validation`, `clearance-gate`, `agent-gates`) and `pull-request-merged.yaml`. Orchestrated delivers
`pull-request-gates.yaml` (generateName `gates-`, the CG-8 trigger shared with the per-gate templates, `cancel-in-progress`, run as
`gate-orchestrator`, `timeouts` tasks 130m / finally 10m / pipeline 140m: `plan` 10m, `run-gates` 1h50m, `finalize`) and `pull-request-merged.yaml`.
The orchestrated template lives in `files/onboarding-templates/gitops-repo-orchestrated/`; in orchestrated mode the template ConfigMap holds
both sets and `delivered.txt` names the two files the gitops repository receives (the per-gate templates stay in it because the onboarding
task builds a cloud app's pin-gate files from them). Fan-out's ConfigMap is unchanged byte for byte. The Repository CR's `concurrency_limit`
is unchanged and counts `gates-` runs.

**The resync.** `deliver-onboarding-files` (the gitops half) removes a `.tekton/pull-request-*.yaml` whose first line is a `# BOILERPLATE` or
`# STUB` marker (or names "The real `<gate>` gate") and that it no longer delivers; that was already so for a retired gate. So the same single
`onboarding-resync` PR adds `pull-request-gates.yaml` and deletes the eleven per-gate files when a repository goes to orchestrated, and the
reverse when it goes back (`pull-request-gates.yaml` starts with `# BOILERPLATE`). It never deletes `pull-request-merged.yaml` (delivered in
both modes), a file without the marker, a file not named `pull-request-*.yaml`, or any other file in the repository. A file a team added
with a copied `# BOILERPLATE` first line and a `pull-request-` name is, as before, taken for the platform's own. With
`clearanceChecks`, `pull-request-agent-gates.yaml` is not delivered in either mode, so the PR deletes ten files, not eleven.
`tests/gates_mode_resync_test.sh` runs the step against a local origin with the ConfigMap each mode renders.

**The resync PR must be able to merge, in both directions.** Its checks come from the `.tekton/` files PaC runs for it: by default the PR's
**head** (`pipelinerun_provenance: source`), which for the switching PR would be the new file set. Going to orchestrated, the head runs only
`gates-`, whose checks the platform App posts, while the ruleset on `main` still requires the PaC App's per-gate checks; going back, the head
runs the per-gate files while the ruleset requires the platform App's. Neither could report what `main` requires. With
`pipelinesAsCode.gitopsRepoProvenance: default_branch` PaC builds every run from `.tekton/` on **main**, so the switching PR is judged by
the files `main` and its ruleset already agree on, and every required check reports on it; it is mergeable in both directions (the
required check names do not change). That is why orchestrated mode fails the render without `default_branch`
(`glidepath-app.gatesMode`). The cost is the known one (security.md): a resync PR's own checks do not test the files it delivers.

**Order (GO-5, GV-1).** Resync PR merged, then `hack/apply-guardrail-ruleset.sh --mode orchestrated --platform-app-id <id> <owner>/gitops-<app>`
rebinds the required checks to the platform App (back to fan-out: `--mode fanout`, which binds them to the Pipelines as Code App). Run it with `--dry-run`
first: its guard reads `main`'s `.tekton/` and refuses (exit 3) a ruleset `main` cannot report: the other mode's file set, a missing gate or gates
file, a trigger older than CG-8, an unreadable or truncated read ([github-ruleset.md](github-ruleset.md)). So run before the resync has merged, it
refuses instead of leaving every PR blocked. Between those two steps a pull request to the repository starts `gates-`, which the PaC-bound
required checks do not accept: merge the resync PR and run the script back to back, one repository at a time, and do not open other PRs there
in between. The reverse switch has the same gap in the other direction.

**`cancel-in-progress` and `concurrency_limit` (found in PaC v0.52.0).** `pull-request-gates.yaml` carries
`pipelinesascode.tekton.dev/cancel-in-progress: "true"`. PaC honours it on a `pull_request` event: when a newer run of the same name
(`gates-`) starts for the same pull request and source branch, it patches the older runs to `CancelledRunFinally`
(`pkg/pipelineascode/cancel_pipelineruns.go`, `cancelInProgressMatchingPipelineRun`); the older run's `finalize` then cancels its children and
closes its check runs `cancelled`. **But** the same function returns the error "cancel in progress is not supported with concurrency limit" when
the Repository CR has `concurrency_limit` above 0, and cancels nothing (PaC logs the error as an event on the Repository). The lab sets
`concurrency_limit` (3) on `gitops-<app>`. So on a repository with a limit the annotation does nothing, and an older `gates-` run is
superseded only the way the orchestrator itself notices: `run-gates` reads the head every 30 seconds and cancels its own children when it moved,
but the older `gates-` run itself runs on until then and holds a queue slot. The spec keeps `concurrency_limit` as it is; dropping it on the
gitops repository for orchestrated mode, or setting `gitopsRepoConcurrencyLimit` to unset, is the other way (the orchestrator caps its own
children, and there is one PaC run per pull request). That is an owner's decision, not made here.

## Current gates

| Gate | What it verifies | Status | Required |
|---|---|---|---|
| `sast` | Static analysis (Semgrep) of the promoted commit's source | real | yes (locked) |
| `image-scan` | Vulnerability scan (Trivy) of the promoted image; findings can be accepted, with an expiry, in the gitops repo's `.trivyignore.yaml` ([image-scan-exceptions.md](image-scan-exceptions.md)) | real | yes |
| `provenance` | Commit signature (gitsign, or a GitHub PR merge by an allowed login) + SLSA provenance (Conforma) | real | yes (locked) |
| `sbom` | Software bill of materials | real | yes |
| `values` | Values-file validation by the validator image (Airframe's by default); check `Glidepath / values-` | real | yes |
| `itsm` | An approved or scheduled change request for the release in the change tool ([change-management.md](change-management.md)) | stub until `itsm.provider` is set, then real | yes once real |
| `api-compat` | The promoted image's signed API spec diffed against the target environment's, with the operations each breaking change touches and whether they are in use ([api-compat.md](api-compat.md)) | real | no (advisory) |
| `qa` | A passing, recent check ride from the shared check-rides repository, attested on the promoted image ([testing.md](testing.md)) | real | no (advisory) |
| `policy-validation` | The release's environments rendered and evaluated offline (Kyverno CLI) against the target cluster's admission policies from its GitOps repo; only Deny/Enforce findings block ([policy-validation.md](policy-validation.md)) | real | yes |
| `agent-identity`, `agent-scope` | With `agentGates.clearanceChecks` on: the Clearance GitHub App's own check runs `Clearance / agent-identity` and `Clearance / agent-scope` (exact names, read by every consumer; no `Glidepath / ...-` form, no `/retest <gate>-`). Identity: Clearance's record of the PR its agent opened, the same head and trailers; scope: only paths that agent may change; a person's or release PR passes as not-agent, and `unattested` is a warning (neutral), never a failure ([agent-gates.md](agent-gates.md)) | real | yes |
| `agent-gates` | Without Clearance's App (no `clearanceUrl`, or `clearanceChecks` off): Glidepath's own check, which asks Clearance, or fails a PR that looks like an agent's when there is none ([agent-gates.md](agent-gates.md)) | real | yes |
| `clearance-gate` | Clearance's deployment gate: the release classified by what its rendered manifests change (tier 0-3) and cleared by policy or by the app's owners in Tower; red while holding ([clearance-gate.md](clearance-gate.md)) | real | no (advisory until every gitops repo has the check; the flip and its order are in [clearance-gate.md](clearance-gate.md#required-or-advisory)) |
| `image-promotion` | Only with catalog `promotion.enabled`: the release image copied by digest to the Flight registry with its signatures and attestations, plus a promotion attestation ([registries.md](registries.md)) | real | yes |

**How `qa` judges a release (2026-10-19, phase 3 of [testing.md](testing.md)).** The gate never runs tests. It
resolves the promoted image like the other image gates, downloads the digest's attestations, verifies each SLSA
provenance against the platform's Fulcio identity and a real Rekor entry (the same cosign flags as
`verify-sast-attestation`), and keeps the `run-testworkflow` entries whose `role` is `check-ride`. Tekton Chains
attests every completed test PipelineRun, failed ones included, so presence is not a pass: one entry must have
`outcome: passed`, `tests-failed: 0`, `workflow-source: argocd:<qa.checkRidesApplication>` (default `check-rides`,
the fence) and be younger than `qa.maxAge` (default `72h`), measured from the attestation's Rekor `integratedTime`
(the provenance's `buildFinishedOn` only if the entry has none). The PR comment carries the counts and the Testkube
execution id on a pass; on a failure it says which of the four was missing: no check ride ran for this digest, it
failed, it was not from the shared repository, or it is too old. A new build is a new digest and needs its own
ride; `/retest qa-` re-reads the registry. `qa` is a content gate: on an eligible rollback it reports without
blocking (ADR-0021 decision 8), which is where an older ride would otherwise trip it.

**`qa` is advisory** (its registry entry has `required: false`, see "Required and advisory gates" above; this
replaced the one-off `qa.required` value on 2026-10-19). While it is, the gate runs on every release PR and posts
what it found, but never fails the check, so an app that has no check ride yet is not blocked while every app
gets one.

**`provenance` on an image with check rides (2026-10-19).** Every check-ride test PipelineRun's SLSA provenance is
attached to the tested digest too ([testing.md](testing.md)), so the Conforma half of `provenance` keeps only the
build provenance (`tekton.dev/pipeline=build` label or a `build-image` task) before `ec validate input`; the test
provenances belong to `qa`. Its commit-signature half resolves the PR number from the revision commit on a
`/retest provenance-` run, where PaC hands over the raw `body.pull_request.number` template string, the way the
other gates' resolve step and PR comment already did ([provenance-policy.md](provenance-policy.md)).

**`pr-number` comes from `{{ pull_request_number }}` (2026-10-28).** The delivered `.tekton/pull-request-*.yaml` files
used `{{ body.pull_request.number }}`, which reads the raw webhook body: a `/retest` arrives as an `issue_comment`
whose body has no `pull_request`, so every retest run showed the template string as its `pr-number` input (the gates
and the `comment-pr` finally task resolved it from the revision, so the result was right, but the input was not). PaC's
own `pull_request_number` variable is set from the PR for `pull_request`, `/retest` comments and check re-runs alike.
The tasks' resolve-from-revision fallback stays, for gitops repos still carrying the old files until their next resync.

**`provenance` accepts a GitHub PR merge (2026-10-20).** The commit-signature half has two paths
([commit-signing.md](commit-signing.md)): gitsign, always on and final for any gitsign signature; and, only for an app
whose admin-owned release-signing policy enables it (off by default), a commit GitHub's web-flow key signed as the
merge of a PR into the default branch, merged by a login in `allowedMergers`, with optional strict mode (every PR
commit gitsign-signed) and required approvals. Before this, 10 of the last 12 releases failed the gate because GitHub's
merge button replaces the signature, and two were merged past it. The policy, signers included, moved out of the app's
`cicd.yaml` into the catalog's `releaseSigning` values (ConfigMap `release-signing-policy`); `cicd.yaml` can only
tighten it. What changes in the trust:

| Claim | gitsign | GitHub merge |
|---|---|---|
| Commit unmodified since signing | yes (Sigstore cert, Rekor) | yes (GitHub's pinned web-flow key) |
| Who signed | an allowed person | GitHub's servers |
| Who caused it | the signer | the PR's `merged_by`, an allowed login |
| Who wrote the code | the signer | the PR's authors; gitsign-verified in strict mode |

A stolen GitHub session can merge, so the GitHub-merge path is weaker on non-repudiation; the gate's results
(`signature-path`, `signature-detail`) and its PR comment say which path verified each release. Since phase 3 the
comment also carries a machine-readable `<!-- glidepath:signature {...} -->` line that Tower seals into the Release
Record and scores ([commit-signing.md: Evidence](commit-signing.md#evidence-how-a-releases-commit-was-proven-2026-10-20-phase-3)).

**How the image gates find the image (2026-10-09).** `sast`, `image-scan`, `sbom`, `qa` and the provenance half of
`provenance` share the `resolve-promoted-image` StepAction: two GitHub API reads against the PR (its base, the
files changed between that base and the head commit, then the one manifest's content) - no clone of the gitops
repo. The manifest is the first changed `*/release.yaml`, else `*/values.yaml`, else `glidepath/releases/*.yaml`;
a PR that changes none of them is not a promotion and the gate says so. `verify-commit-signature` reads the PR's
commits the same way for the `X-App-Repo`/`X-App-Commit` trailers, and `validate-values` fetches the PR head one
commit deep and takes its changed files from the same compare. Every gate pipeline passes `pr-number` for this;
without it (a manual run) each falls back to the revision's own commit. Before this every gate full-cloned the
gitops repo to diff one commit, and a release branch with more than one commit broke the three image gates.

**Release Record PRs are not releases.** Tower's Release Record poller opens PRs on the gitops repo from
`release-record-<app>-<hash>` branches that only add `releases/<app>@<version>.yaml`. Every gate template's
trigger excludes them (`!head.ref.startsWith("release-record-")`); before 2026-10-09 they matched
`startsWith("release-")` and the image gates failed on each one - 135 of 284 historical `extract-promoted-image`
runs.

`provenance` and `policy-validation` are deliberately separate gates, not one - the
former is about the *commit*'s signer identity and the *image*'s provenance attestation
(commit-signing.md, provenance-policy.md), the latter is about the *rendered
manifest*'s compliance with cluster admission policy. Different failure modes, different
fixes, kept as independent required checks rather than folded together.

## The values gate (`values`, registered 2026-09-27)

`values-validation` runs a **validator image** against every `values.yaml` a gitops PR changes (a release PR, or a
human's or an agent's hand edit) and fails the check on a non-zero exit. Glidepath does not know what the files
mean: the image is `valuesValidatorImage` in the catalog values, and it must provide
`validate-values [--app NAME] FILE...` on its PATH. The Hangar default is Airframe's `airframe-validate` image
(strict keys, component XRD specs, `helm template`), so Glidepath stays installable without Airframe: use another
image, or never register the gate.

The image also carries the cluster's default chart (`/opt/airframe/charts`), and the values, policy-validation and
clearance gates render with that copy only an environment on the **default chart at its pinned revision**: the
repository, path and `targetRevision` of `defaultChart`. An environment that pins the same chart at another
`targetRevision` (a canary of a newer Airframe chart) is an own chart: it is fetched at that revision and rendered
with it, like a chart from another repository. So the copy must be exactly `defaultChart.targetRevision`, and one
value sets both: the image defaults to `<valuesValidatorRepository>:<defaultChart.targetRevision>`, and the gates
compare against the same value. An override `valuesValidatorImage` cannot be checked that way (its tag need not be
the chart's), so it needs `valuesValidatorChartRevision`, the revision it bakes, and the catalog does not render
unless that equals `defaultChart.targetRevision`. Move both with every chart bump. The render failing is the
fail-closed choice: guessing would render an unknown chart as the default one.

The chart lookup fails closed as well. If `cicd.yaml` cannot be read for the lookup, the lookup returns nothing, or one of the
`DEFAULT_CHART_*` inputs is unset, the task fails with a message naming the input or setting at fault. It never falls
back to the default chart. The read of the app's `cicd.yaml` from GitHub is part of the lookup: a 404 means the app has none (the default chart), and any other failure fails the task. An environment whose `cicd.yaml` names no chart is still the default chart: that is a valid
answer, and it is told apart from a failed lookup.

Pieces: Task `validate-values`, Pipeline `values-check`, onboarding template
`gitops-repo/pull-request-values.yaml` (runs on every PR to `main` that touches a `values.yaml`).

**Rollout order matters.** Registering the gate in `releaseGuardrails` makes `detect-bypass-merge` treat its
check as required on every merge, so:
1. Publish the validator image and make its package public.
2. Let the onboarding-resync PR (which adds `.tekton/pull-request-values.yaml`) merge in every gitops repo.
3. Only then add `values` to `releaseGuardrails` (status `real`; the name must match the PipelineRun's `generateName` prefix, `values-`, because `detect-bypass-merge` looks up the check `Glidepath / values-`). From then on a merge
   with that check red is reported as a bypass. (Since 2026-10-19 the registry entry can also be added early
   with `required: false`: the gate then reports without blocking, the `validate-advisory` task in place of
   `validate`, and flipping it to `true` later is a one-line change.) It does **not** make the check required on other PRs
   (a human's or an agent's hand edit to a `values.yaml`): that is the GitHub ruleset's required-status-checks list,
   a separate setting kept in sync by hand (see "Branch protection" below). Add `Glidepath / values-` there.
Before step 3 the check runs and reports but does not block.

## Removing a gate

Delete its onboarding template file
(`charts/glidepath-app/files/onboarding-templates/gitops-repo/pull-request-<name>.yaml`)
and its `releaseGuardrails` entry. If it had a dedicated Pipeline/Task (a promoted-to-real
gate), remove those too once nothing else references them. Worked example: the
`image-promotion` retirement, 2026-10-09 (ADR-0025). Three things to know:

- **Already-onboarded gitops repos** still have the old `.tekton/pull-request-<name>.yaml`
  until their next onboarding-resync PR. Since 2026-10-09 that resync removes a
  platform-generated gate file whose template no longer exists (it recognises its own
  files by their `# STUB` / `# BOILERPLATE` / `# The real ... gate` first line; a
  tenant's own `.tekton` file carries no such marker and is left alone, as before).
  Trigger a resync for every app after the gate is removed.
- **The catalog Application does not prune.** Removing a Pipeline/Task from the chart
  leaves the live object in `platform-catalog` (OutOfSync, still resolvable). Delete it by
  hand once every gitops repo's resync has merged - until then the stale `.tekton` file
  still runs against it, which is the safe order.
- **Branch protection** on the gitops repo's `main` still lists the old check name as
  required (see below) - a required check that no PR will ever produce again blocks every
  future release PR from merging until removed.

## Branch protection

> **Gap (2026-09-27):** in practice the enforcement is a **GitHub ruleset** on the gitops repos, and it is an integral,
> mandatory part of a Glidepath install: without its required-status-checks list none of these gates block a merge.
> This section still describes classic branch protection. The ruleset is documented, and audited against a real export, in
> [github-ruleset.md](github-ruleset.md); generate and apply it with `hack/apply-guardrail-ruleset.sh`. Read that first.

Not IaC-managed by this platform (release.md's own "Onboarding" section covers the
one-time per-repo setup) - `releaseGuardrails` and branch protection's required-status-
checks list are two independent settings that must be kept in sync **by hand**. Adding a
gate here without also adding it to branch protection means the check runs and reports,
but never actually blocks a merge. Removing a gate without removing it from branch
protection means every future release PR is permanently unmergeable (a required check
that will never run again). Neither mismatch is caught automatically - update both
together.

## RESOLVED 2026-09-05: `sast` no longer fails closed - Rekor is live

Rekor was deployed for real (`docs/admin/provenance-policy.md`), Tekton Chains now
uploads to it, and `verify-image-provenance.yaml`/`verify-sast-attestation.yaml` do real
tlog verification (`--insecure-ignore-tlog=false`) instead of checking the cert against
wall-clock now. Live-verified through a real release PR: both gates' cosign checks now
print `Verified OK` using the Rekor entry's own `integratedTime`, independent of how long
release-time re-verification takes. The rest of this section is left as written for
historical accuracy - the structural problem it describes is real, it's just fixed now
via the first option listed under "not fixed here" below.

## Historical: `sast` failed closed on essentially every real release

**Found live 2026-08-23. Two
gates failed in the same test run for what first looked like the same reason; live
evidence showed they're actually two different problems (see the `provenance` fix
just above for the other one - a slow-but-legitimate `ec validate` policy evaluation
tripping its own 5-minute internal cap, now given more headroom).

`sast`'s failure is different and NOT fixed by a bigger timeout.
`verify-sast-attestation.yaml` re-verifies the Fulcio leaf certificate that Tekton
Chains attached to the *build*-time attestation, at *release-PR* time - necessarily
minutes later, since build->test->deploy->release all run first. This platform's Fulcio
issues leaf certs with a **10-minute validity window** (confirmed live: `openssl x509
-noout -dates` on the real cert used in the failed check, `notBefore`/`notAfter` exactly
10 minutes apart), and deliberately runs with Rekor/tlog verification disabled
(`transparency.enabled=false`, `--insecure-ignore-tlog=true` - see
provenance-policy.md). Without a tlog entry to anchor "this cert was valid *at
signing time*", cosign has no choice but to check the cert against wall-clock *now* -
and by release-PR-check time it's routinely already expired. Confirmed with `openssl
verify`, not just cosign's own terse error: `error 10 at 0 depth lookup: certificate has
expired`. (`verify-image-provenance.yaml`'s own cosign check does the same
leaf-cert-against-now verification and is exposed to the identical risk - it happened to
still be inside the 10-minute window on this particular run, "Verified OK" printed right
before the unrelated `ec validate` timeout, but that's timing luck, not a guarantee.)

This is **structural, not a resource-contention flake**: any release where more than
~10 minutes elapse between the build stage and the release-PR check running (i.e.
essentially all of them - test+deploy+release plus PR-check scheduling delay reliably
exceeds 10 minutes) will fail `sast` closed, every time, regardless of cluster load, and
`provenance` is one slow evaluation away from the same fate. The `image-scan`/`sbom`
gates aren't affected the same way - they scan/sign fresh at check time rather than
re-verifying an old cert.

Not fixed here because the real fixes are all bigger platform decisions than "reroute
the guardrails," and one of them was already tried and deliberately shelved:

- **Enable Rekor** (the sigstore-native fix - a tlog entry lets a later verification
  check cert validity *at signing time* instead of *now*). Previously attempted and
  abandoned after repeated live failures caused by the dev cluster's then-unstable local runtime,
  not a design objection - see the prior Rekor-install session notes. Would need to be
  re-attempted deliberately, not as a side effect of this work.
- **Run a Timestamp Authority (RFC3161)** as a lighter-weight alternative to full Rekor -
  cosign supports `--timestamp-server-url` for exactly this. Still new infrastructure to
  build and operate, not yet evaluated.
- **Do not** widen `--insecure-ignore-*` further to also ignore cert expiry - that
  discards the one thing short-lived-cert verification is actually for (proving the key
  that signed this wasn't already compromised/rotated away by the time anyone checks),
  not a fix.

Until one of these is decided and built, treat `sast`/`provenance` failures on a real
release PR as expected/known, not a signal something regressed - `/retest` will not help
(the cert only gets *more* expired). Bypass sits behind existing break-glass tooling
(`detect-bypass-merge.yaml`, release.md's "Break-glass" section) if a real release
needs to merge in the meantime.
