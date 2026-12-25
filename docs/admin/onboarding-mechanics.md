# Onboarding mechanics

How a repo actually gets from "nothing" to "a real, ArgoCD-managed CI/CD Application" -
the operator-facing counterpart to [../user/install-guide.md](../user/install-guide.md).

`cicd.yaml` is the app chart's own values file: every resource the platform creates
for an Application conditionally renders off what `cicd.yaml` declares (see
`charts/glidepath-app/templates/_helpers.tpl`'s `glidepath-app.hasStage`).

**Checks-only repositories.** A `cicd.yaml` with no `build` is a checks-only repository
([../user/cicd-yaml-reference.md](../user/cicd-yaml-reference.md#checks-only-repositories)):
configuration only, such as a team's agent definitions (Airframe's `AgentRepository` writes one).
It is onboarded exactly like an app (a `tenants/<name>/identity.yaml`, the namespace, the
Pipelines-as-Code `Repository`, `pipeline-runner`) and receives the always-on `.tekton/` files,
and nothing else: `glidepath-app.checksOnly` turns off the build cache PVC, the Ground
`AppProject` and `ApplicationSet`, the promote and rollback templates, the cloud deployer and the
gitops `Repository`, and `deliver-onboarding-files` generates no flow, scaffolds no `glidepath/`
files and skips the gitops repo. Because the chart's `values.yaml` has no `build` default, the
absence of `build` is visible to the templates; every template that reads a `build.*` field
defaults it itself.

Onboarding is ArgoCD-managed end to end. An `ApplicationSet`
(`charts/glidepath-control-plane/templates/argocd/tenant-onboarding-applicationset.yaml`)
generates one `Application` per tenant from a git `files` generator scanning
`tenants/*/identity.yaml`. Onboarding a new Application, or changing an existing one's
`platformIdentity`, is "add/edit a file in `tenants/`, get it reviewed" - never a manual
CLI command.

## Checking a tenants repository

The `ApplicationSet`s run with `missingkey=invalid`: a missing field raises no error and becomes the text `<no value>` in
an `Application`. `tools/check_tenant_identity.py <tenants repository root>` reads every identity file
(`tenants/<app>/identity.yaml` and `tenants/<app>/<env>/identity.yaml`) and fails, naming file and field and never a
value, on:

- YAML that does not parse;
- a field the `ApplicationSet`s use without a default that is missing, empty or not a string (quote `yes`, `on` and
  numbers);
- a `type` other than `app` or `infra`, or an optional field of the wrong type;
- a folder name that differs from the app or environment inside the file;
- two sources of one `Application` name in one Argo CD namespace (`shop` with the environment `web-prod` and `shop-web`
  with `prod` are both `shop-web-prod`);
- an identity file at a depth that no `ApplicationSet` reads.

The script's header says which `ApplicationSet` reads which field. A tenants repository runs it through the reusable
workflow, pinned to a full commit of this repository; the script comes from that same commit:

```yaml
# .github/workflows/identity.yaml in the tenants repository
name: identity
on:
  pull_request:
  push:
    branches: [main]
permissions:
  contents: read
jobs:
  identity:
    uses: <owner>/glidepath/.github/workflows/tenant-identity.yaml@<full commit SHA>
```

It needs no secret and no repository setting while this repository is public; the tenants repository's Actions must
allow this workflow and `actions/checkout`. In a private tenants repository each run uses paid Actions minutes.

**On a pull request a fault can block the merge. On a push to `main` the check only reports it:** the commit is already
there and the `ApplicationSet`s read it. Airframe writes some of these files by direct push, so for those the red run
is the signal, and the fix is a new commit.

## One-time platform setup

The control plane and catalog charts are cluster-wide singletons, installed once per
cluster - see [installation.md](installation.md).

## Onboarding one Application

1. **Install the platform's GitHub App on the app's repo** - the one manual,
   GitHub-side prerequisite. The Pipelines-as-Code `Repository` CR itself is rendered
   by the chart (`charts/glidepath-app/templates/pipelines-as-code/repository.yaml`,
   gated on `platformIdentity.registerPipelinesAsCode`, default `true`) - not a separate
   manual step.

   **If `cicd.yaml` will declare a `release` stage, the App also needs installing on the
   `gitops-<app-name>` repo** ([release.md](release.md) step 3) - a second, easy-to-miss
   repo, not covered by installing on the app repo alone. This bites private gitops
   repos specifically: a GitHub App installed with "selected repositories" doesn't
   automatically gain access to a new repo regardless of its visibility, and
   `deliver-onboarding-files`'s push to that repo fails outright until the App is
   explicitly added there. Confirmed live 2026-08-22 against a real private
   `gitops-checkout-api` repo.

2. **The developer adds `cicd.yaml`** to their repo root. The `tenant-onboarding`
   `ApplicationSet` reads it live from there - a push to `main` takes effect on
   ArgoCD's next sync, with no separate copy to keep up to date.

3. **An operator adds `tenants/<app-name>/identity.yaml`** to this repo (via a
   reviewed PR, never the app repo) - the handful of infra-identity values that aren't
   pipeline configuration, so `schemas/cicd.schema.json` never carries them and a
   developer's own commit can never influence them (they flow into governance
   policy-config lookups, secret resolution, and which `gitops-<app>` repo a release
   PR targets):

   ```yaml
   platformIdentity:
     appName: <app-name>
     type: app  # or infra - see naming-conventions.md
     gitopsRepoUrl: https://github.com/<org>/gitops-<app-name>  # "" if no release stage
     appRepoUrl: https://github.com/<org>/<app-name>            # always required
     githubOwner: <org>
     catalogNamespace: platform-catalog
     # extraGitopsRepos: [https://github.com/<org>/gitops-cluster-<name>]  # optional
   ```

   All six top-level fields must be present (even as `""`) - the `ApplicationSet`'s own
   Go-template evaluation errors on a genuinely-missing key. `appRepoUrl` can't be
   `""` for any tenant: the `ApplicationSet`'s second source reads `cicd.yaml` live
   from exactly this URL. There's no `tenantNamespace` field - the execution namespace
   is *computed* from `type`+`appName` as `<type>-<app-name>-cicd`, so it can't drift
   from convention (see [naming-conventions.md](naming-conventions.md)).

   `extraGitopsRepos` is optional - full URLs of extra gitops repos (beyond
   `gitops-<app-name>`) this app's CI needs write access to, e.g. `gitops-image-bump`
   for an app whose deploy target isn't its own `gitops-<app-name>` repo (a
   hand-deployed singleton writing into a shared `gitops-cluster-*` repo instead - see
   `docs/backstage-design.md` in the `idp` repo for a real example). Rendered as an
   extra `Repository` CR grant by `glidepath-app`'s `repository.yaml`. It's a list,
   so - unlike the six scalar fields above - it can't be forwarded through the
   `ApplicationSet`'s Helm `valuesObject` (`goTemplate`'s per-field substitution can't
   emit array items); the `ApplicationSet`'s third source $refs this whole
   `identity.yaml` file as an extra `valueFiles` entry instead, specifically so
   list-shaped fields like this one reach the chart. A real bug where this field
   silently vanished (missing from `valuesObject`, no third source yet) was found and
   fixed 2026-08-29.

   `platformIdentity` isn't a key `schemas/cicd.schema.json` permits -
   `additionalProperties: false` rejects any `cicd.yaml` that tries to define it. This
   is enforced structurally, not just by convention: the `ApplicationSet`'s Helm
   `valuesObject` (built only from this identity file) takes precedence over
   `valueFiles` (the app repo's live `cicd.yaml`, and this identity file itself) for
   any overlapping key - verified directly against a live cluster, not just a template
   diff.

4. **Provision the target Deployment first.** `deploy-manifests.yaml` patches an
   existing `Deployment` named `<app-name>` in `<type>-<app-name>-<env>` for each
   environment `cicd.yaml` declares - it doesn't create the Deployment or its
   namespace. Apply a minimal Deployment/Service by hand before step 5, or the sync
   fails outright (`env/deploy-rbac.yaml` needs the namespace to already exist to grant
   namespaced RBAC in it). If `cicd.yaml` also declares `release`, pre-seed the gitops
   repo too - see [release.md](release.md).

5. **ArgoCD installs the app chart** - nothing to run by hand. Once step 3's identity
   file lands on this repo's default branch, the `ApplicationSet` creates/syncs a
   three-source `Application` named `<app-name>-cicd`: one source is this platform's
   own chart, one reads `cicd.yaml` live from `appRepoUrl`, and one reads this same
   `identity.yaml` live from the tenants repo (see `extraGitopsRepos` above). This
   provisions
   `pipeline-runner` + RBAC, only the stage-transition Triggers `cicd.yaml` actually
   declares, env-deploy RBAC per declared environment, the build-cache PVC, the
   release AppProject/Application/DORA RBAC (if `release` is declared), the
   ephemeral-envs `ApplicationSet` (if enabled), the governance policy ConfigMap, and
   an `ExternalSecret` for `registry-credentials`. Editing `cicd.yaml` and letting
   ArgoCD auto-sync is how an Application's shape changes later - `prune: true` removes
   whatever a stage removal makes unnecessary.

6. **`.tekton/` boilerplate delivery.** A push to the app repo's `cicd.yaml` fires
   `onboarding-resync.yaml` (a real Pipelines-as-Code CEL extension,
   `"cicd.yaml".pathChanged()`), which opens a PR against the app repo (and gitops
   repo, if any) with the generated `.tekton/*.yaml` files. Merge it once - these files
   are never hand-edited. `git status --porcelain` inside that delivery step skips
   opening a PR when nothing changed, so this is safe to fire often.

   **Bootstrapping this for a brand-new app is automatic**, not a step you do by hand:
   `.tekton/onboarding-resync.yaml` is itself one of the files this mechanism delivers,
   so on a repo where `.tekton/` doesn't exist yet, no `cicd.yaml` push (past or future)
   can trigger it - PaC only matches against `.tekton/*.yaml` files already committed at
   the pushed ref. `templates/hooks/onboarding-resync-bootstrap.yaml` (an Argo CD
   `Sync` hook on this Application) closes this gap: it fires on every sync, checks whether
   `.tekton/onboarding-resync.yaml` already exists on the app repo, and only if not,
   creates the bootstrap `PipelineRun`. Past the first real delivery, PaC's own
   `cicd.yaml`-push resync owns `.tekton/` and this hook is a no-op on every later sync.

7. Push to `main`. Watch the Grafana dashboard.

## Offboarding one Application

Remove `tenants/<app-name>/` from the tenants repo. The `ApplicationSet` deletes `<app-name>-cicd`, which deletes what
the app chart rendered. The chart's three AppProjects (`<type>-<app-name>-cicd` in `argocd`; `<type>-<app-name>-cicd-pr`
and `<app-name>-lower` in `argocd-apps`) carry `resources-finalizer.argocd.argoproj.io`: each stays `Terminating` while
any Application names it, so those Applications can still delete their workloads. Argo CD re-checks a Terminating
project on its resync, so a project and `<app-name>-cicd` can outlast the last Application by up to
`timeout.reconciliation` (plus jitter). Nothing needs editing by hand.

- The same wait applies when a `cicd.yaml` change drops the release stage or preview environments: the sync of
  `<app-name>-cicd` stays `Running` until the pruned project is gone.
- An Application created by hand in one of these projects keeps it `Terminating` until that Application is deleted. The
  controller logs `Cannot remove project ... as is referenced by N applications`.
- Re-adding the app while a project is still `Terminating`: wait for the old Applications and the project to go first.

**The pipeline namespace goes too.** The chart renders `<type>-<app-name>-cicd` (`templates/namespace.yaml`), so it is
deleted with `<app-name>-cicd`, and Argo CD keeps the Application until the namespace is gone.

| Lost with the namespace | Kept elsewhere |
|---|---|
| PipelineRuns, TaskRuns and their pods. A run still going is cut off and is not archived | Finished runs and their step logs, in Tekton Results, outside the namespace, for its 30 days ([tekton-results.md](tekton-results.md)). Logs whose upload had not finished are lost |
| Release records (`release-tracking-*`), with their gate verdicts | The release pull requests and the files in the gitops repository |
| Change classifications (`change-kind-pr-*`), gate reports and gate child registrations | The check results and comments on the pull requests |
| The build cache and per-run volumes (PVCs), Events | Nothing; images, signatures and attestations are in the registry |
| Secrets, ServiceAccounts, RBAC, policy and onboarding ConfigMaps | Their sources: the secret store, this chart, `cicd.yaml` |

glidepath-api finds an app by its namespace, so it no longer serves the removed app's archived runs; read them from
Tekton Results directly. An app added again under the same name starts with an empty history.

- **Stuck?** An object in the namespace whose finalizer is not cleared holds the namespace and the Application. Tekton
  Chains and Tekton Results put finalizers on runs. `kubectl get ns <namespace> -o yaml` names what remains under
  `status.conditions`; fix the controller that owns the finalizer.
- **Nothing happens yet?** Argo CD starts to delete an Application only when no sync of it is in progress, and a failing
  sync that waits for its next retry counts as in progress. With the default five retries that takes a little over five
  minutes; a sync that waits for a hook that never finishes has no limit. `argocd app terminate-op <app-name>-cicd` ends
  the sync.
- **Only removing the app deletes it.** The Namespace is annotated `Prune=false`, so a chart that stops rendering it
  leaves it in place. That holds only while the `ApplicationSet` sets no `managedNamespaceMetadata`, which would
  overwrite the annotation.
- **To keep the namespaces again**, change the annotation to `Prune=false,Delete=false` rather than removing the template.

### Removing every app at once

Deleting the tenant-onboarding `ApplicationSet` deletes every `<app-name>-cicd` Application, and with them every pipeline
namespace. It is annotated `argocd.argoproj.io/sync-options: Prune=confirm,Delete=confirm`, so Argo CD waits for a person
before it prunes it (removed from the chart, or renamed) or deletes it with the Application that owns it,
`glidepath-control-plane`. Until then that sync, or that deletion, does not finish. Where that Application syncs without
pruning, a confirmed sync finishes and leaves the `ApplicationSet` in place.

To go ahead, for example to uninstall Glidepath, confirm on the owning Application **after** the sync or deletion has
started; Argo CD ignores an earlier confirmation. Use the button in the Argo CD UI, or one of:

```shell
argocd app confirm-deletion glidepath-control-plane
kubectl -n argocd annotate applications.argoproj.io glidepath-control-plane --overwrite \
  argocd.argoproj.io/deletion-approved="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
```

The `platform-onboarding` AppProject carries `resources-finalizer.argocd.argoproj.io`, so it goes after the Applications
that need it. Expect an uninstall to take as long as its slowest Application: over five minutes when one has a failing
sync (see "Nothing happens yet?" above). After the last one the AppProject can wait for one more
`timeout.reconciliation` (two minutes by default). A confirmation covers everything in that sync or deletion that waits for one. To stop instead, end the sync
(`argocd app terminate-op glidepath-control-plane`); a deletion that has started cannot be taken back.

**What it does not guard.** Nobody is asked, and the Applications and their namespaces go, when:

- someone deletes the `ApplicationSet`, an `<app-name>-cicd` Application or a namespace directly, with `kubectl` for example;
- identity files leave the tenants repository, by mistake or not, one or all of them. A changed `appName` counts as a
  removal too. Review and the [check above](#checking-a-tenants-repository) are the guard there, and the check does not
  object to a file that is gone.

An identity file that is emptied but still there removes no app: its Application gets an invalid name, and the
`ApplicationSet` stops with an error before it deletes any. No app is removed until the file is repaired. The app itself
is not untouched: its chart reads the same file, so optional settings fall back to their defaults until then. An emptied
`extraGitopsRepos`, for example, prunes the `Repository` objects of those repositories.

## Keeping onboarding boilerplate in sync

Two things used to go stale silently: an Application's `cicd.yaml` changing (nothing
re-rendered the app chart), and the platform's own onboarding templates changing
(nothing re-delivered already-onboarded repos' copies). Both are solved the same way
now - `onboarding-resync.yaml` fires on any `cicd.yaml` push and re-delivers current
templates regardless of which side went stale. Templates live in a ConfigMap
(`charts/glidepath-app/templates/configmaps/onboarding-templates.yaml`, one per
Application, not baked into the toolbox image), so an edit takes effect on that
Application's next `helm upgrade` - though it does mean updating N already-onboarded
Applications individually to propagate a template change.

The app chart's own resources (Triggers, RBAC) re-render on a `cicd.yaml` change too,
for the same reason: the `ApplicationSet`'s generated `Application` reads `cicd.yaml`
live from the app repo, so one push reaches both halves without a manual step.

### What the resync scaffolds, once

Never for a checks-only repository (no `build`). Otherwise, besides `.tekton/`, the resync creates - only when missing, never overwriting - `glidepath/base.yaml`,
`glidepath/pr-env.yaml` and `glidepath/envs/<env>.yaml` for every Ground environment `cicd.yaml` declares
(known-gap #17). Since 2026-10-12 a Ground environment added *after* the first one also gets
`glidepath/envs/<env>.release.yaml`, copied from the Ground environment before it in `cicd.yaml`'s order, as its
own commit in `deploy-manifests.yaml`'s convention (`Deploy <app> to <env>: <image>`), so Backstage's deploy
history reads it as a deploy. Without that the new environment was an empty namespace: the chart renders no
workload without `release.image`, and the pipeline's deploy step only runs on the next *source* push, which a
`cicd.yaml` or `glidepath/` change never is. Not seeded when the environment runs no workload
(`rollout.enabled: false` / `rollout: null` in `base.yaml` or its own file, the same check `deploy-manifests.yaml`
makes) or when the previous environment has no release file yet. The deploy step overwrites the file on its next run.

Every commit the mechanism makes (the re-sync, the governance-check re-sync, the seed above) carries a `Signed-off-by:` trailer with the
automation's own name and address, the identity the commit is authored as, so the `dco` check passes on the PR. A repository that adds `dco`
needs nothing else.

### Triggering a resync, and what "nothing to deliver" means

A resync fires only on a push to the **app repository's `main`** that changes `cicd.yaml` (or `.tekton/flow-pr-build.yaml`): the trigger
file's CEL is `"cicd.yaml".pathChanged()`, which reads the pushed commit's changed files. Nothing in Glidepath fires one on a timer or when
the platform's templates change, on purpose: the platform never opens pull requests in a repository on its own schedule. To resync one app
after a platform upgrade (both its app repository and its gitops repository are redelivered by the same run), **ask glidepath-api, which opens a pull request** (below).
Do not push a `# resync` line straight to `main`: Clearance counts a direct push as unvouched, which can raise that app's next release to
tier 3. Watch the `onboarding-resync` PipelineRun in `<type>-<app>-cicd` (`kubectl -n app-<app>-cicd get pipelinerun`) after the merge, then its
TaskRun's `step-deliver-app-repo-files` and `step-deliver-gitops-repo-files` logs, and merge the resync pull request in each repository
(`onboarding-resync` branch, one open PR per repository at a time).

#### Resync through a PR, not a push to main

`POST /v1/apps/{app}/onboarding/resync` (platform-admin, tier T2: verb `resync` on `onboarding.glidepath.hangar.io`, bound with the control
plane chart's `api.onboardingAdmins`; [api.md](api.md#resync-the-onboarding-files)) starts the app's `resync-onboarding` run, whose
catalog Pipeline `resync-pr` (Task `propose-resync`) opens a pull request on the app repository (an InfraService's `gitops-infra-<name>`
repository, where its `cicd.yaml` lives) that changes **one line** of `cicd.yaml`:

```yaml
# glidepath-resync: 0.16.0
```

A person merges it. The merge is a push to `main` that changes `cicd.yaml`, so the existing trigger above fires `onboarding-resync`, which
delivers the files as pull requests of its own. The stamp is a YAML comment: the validator and the build see nothing, and a `cicd.yaml`
change never builds (the config-only exemption). The Task mints the same single-repo GitHub App token as `deliver-onboarding-files`; the API
itself pushes, merges and opens nothing.

- **The version** is the request's `version` (letters, digits and `. _ + -`), else the catalog version the API is configured with
  (`api.catalogVersion`). Use a new label to resync again: a `cicd.yaml` that already carries the stamp is reported `already-stamped` and no
  PR is opened. One open PR per version at most (branch `glidepath-resync-<12 hex of the version's sha256>`, so two labels never share a
  branch); asking again returns it. The app repository's default branch must be `main`: the trigger only fires on a push to `main`, so the
  run fails before pushing anything otherwise.
- **The whole fleet** after a platform upgrade: `POST /v1/onboarding/resync` starts one run per app and InfraService (or per name in `apps`).
  One app failing does not stop the rest; each row carries its own `error`. An app whose chart does not render the `resync-onboarding`
  template yet is refused with a hint (helm upgrade it first).
- **Where the PR URL is:** the run's result `pr-url` (`kubectl -n <ns> get pipelinerun resync-<app>-<hash> -o jsonpath='{.status.results}'`).
- **Option (b)**, the API creating the `onboarding-resync` run itself with no commit at all, was not built: it would give the API a second
  privileged Pipeline to start. Option (a) leaves a reviewed merge for Clearance to vouch for.

**A release pull request opened before the resync merged.** By default Pipelines-as-Code builds a pull request's runs from the `.tekton/`
files on that pull request's own head, so a release pull request opened before a gitops repository's resync keeps starting gates from
the old files (a gate whose Pipeline gained a workspace fails with `InvalidWorkspaceBindings`) and `/retest` cannot fix it: resync when
no release pull request is open, or close it and promote again. With `pipelinesAsCode.gitopsRepoProvenance: default_branch` (Apron:
`glidepath.gitopsRepoProvenance`) the gitops repository's runs are built from `.tekton/` on its default branch instead, so a
release pull request opened at any time is judged by the current files and a `/retest` after the resync merges is enough. The trade-off
is that a resync pull request's own checks run the files on `main`, not the ones it delivers. Once every gitops gate fires on every pull
request to `main` (change-aware release gates, CG-8), a resync PR runs all of them on the files already on `main`, and each reports n/a: it
changes nothing deployable. Details: docs/admin/security.md.

**Switching `gates.mode`.** The gitops half delivers the file set the mode names (`delivered.txt` in orchestrated mode, every file of the ConfigMap
otherwise) and removes the marker-carrying `pull-request-*.yaml` files it no longer delivers: one resync PR adds `pull-request-gates.yaml` and deletes
the eleven per-gate files, and the reverse on the way back. The PR is judged by `.tekton/` on `main` (`gitopsRepoProvenance: default_branch`, which
orchestrated mode requires), so it can merge in both directions. Details and the order of the steps:
[release-guardrails.md](release-guardrails.md#switching-modes-gatesmode).

The gitops step's last log line is one of two facts, each with its count:

- `gitops repo: N of M template files differ from .tekton/ (...) - opening the resync PR`
- `gitops repo: nothing to deliver - M template files compared, 0 differ from .tekton/`

Both come from `git status --porcelain` captured into a variable, so a failing `git` fails the step. Before 2026-11-15 the decision was
`git status --porcelain | grep -q .`; under `pipefail` an early `grep` exit gave git SIGPIPE and the step logged "already up to date" for a
repository eleven files behind (twice, on the lab; docs/admin/security.md upgrade note). If a resync says nothing to deliver and a
check on a release PR still cannot start, compare the repository's `.tekton/` with the ConfigMap `onboarding-templates-gitops-repo` in the
app's `-cicd` namespace and trigger again.

## A real deadlock this mechanism can fall into (found and fixed live)

`onboarding-resync`'s own trigger file - the thing that would deliver a fix - is
*itself* one of the files this mechanism regenerates. If a required param gets added
to `onboarding-resync.yaml`'s Pipeline (or `release.yaml`'s) after a tenant already
onboarded, that tenant's stale trigger file omits the new param, so the very
PipelineRun that would regenerate it fails Tekton admission (`ParameterMissing`) before
running - nothing can self-heal from that state. Fixed by making
`onboarding-resync.yaml`'s params optional wherever derivable (e.g. `app-type` from
`app-namespace`'s own naming convention). **Lesson for next time a required param is
added to a Pipeline a stale committed trigger file might invoke**: give it a derivable
default, or every already-onboarded tenant needs one manual resync PipelineRun before
the fix reaches it on its own.

**A quieter sibling of the same bug, found live 2026-08-23**: `gitops-repo-url` was
already optional (`default: ""`), so it never caused the hard deadlock above - but it
had the same underlying gap, no derivable fallback, just a softer failure mode: a
tenant whose committed trigger file ever got a wrong/stale value (found via a real
tenant, `checkout-api`, whose `.tekton/onboarding-resync.yaml` was bootstrapped by
copying a donor app's files and never got this one field corrected) silently skips
gitops-repo delivery on *every* resync, forever, with only a log line
(`"gitops repo: no gitops-repo-url param given (release stage not declared),
skipping"`) as a clue - easy to misread as a real failure when it's actually a graceful,
permanent no-op. Fixed the same way as `app-type`: `deliver-onboarding-files.yaml`'s
`deliver-app-repo-files` step now derives `gitops-repo-url` from the
`gitops-<app-name>` convention whenever it's empty AND `cicd.yaml` actually declares a
release stage (checked across every flow's `steps`, not just each flow's first step -
`release` is typically the *last* stage in a chain). Same self-heal shape as `app-type`:
fixes the committed trigger file for *next* time, not the current run's own delivery -
merge the resulting PR and push `cicd.yaml` once more to see gitops-repo delivery
actually happen. **Same lesson applies more broadly**: any param here without a
derivable fallback can go silently stale forever, not just hard-deadlock - worth a
derivation whenever one's safely possible, not only when a missing param would fail
admission outright.
