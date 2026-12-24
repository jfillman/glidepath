# The GitHub ruleset that enforces the guardrails

**This is a mandatory part of a Glidepath install.** The gates (`sast`, `image-scan`, `provenance`, `sbom`, `values`,
`itsm`, `qa`, `policy-validation`) only report; the ruleset's required-status-checks list is what stops a merge.
Nothing is blocked without it. (Until 2026-10-09 an `image-promotion` check also waited on its sibling gates; it was
retired as a stub, ADR-0025, and the audited export below predates that and still lists it. With catalog
`promotion.enabled` a real `image-promotion` check is back, ADR-0029, and `hack/apply-guardrail-ruleset.sh` requires
it whenever the values it is given (`-f`) turn promotion on, as the chart's effective registry does. It has no `.tekton`
file: only the promotion fan-in starts it, on a release PR once every required gate is green. On a PR that is not a
release PR (onboarding resync, Release Record, docs, a hand edit that changes no image) the fan-in, run by whichever gate
finishes, posts `<applicationName> / image-promotion-` once as a completed `neutral` check titled `n/a: not a release PR`,
which the ruleset counts as passed, so the check never blocks such a PR. A release PR never gets the n/a.)

Reference: [`reference/glidepath-guardrail-checks.ruleset.json`](reference/glidepath-guardrail-checks.ruleset.json), an export of
the ruleset from `gitops-flight-api` (audited 2026-09-27, so its checks carry PaC's default application name,
`Pipelines as Code CI`; Hangar's is now `Glidepath`, [github-app.md](github-app.md)). Generate and apply it with
[`hack/apply-guardrail-ruleset.sh`](../../hack/apply-guardrail-ruleset.sh), which builds the check list from
`releaseGuardrails` so the two cannot drift.

## What it is

One **repository** ruleset per gitops repo (`gitops-<app>`), named `Glidepath Guardrail Checks`, target `branch`, on the
default branch. GitHub has no account-wide ruleset on a personal account, so it is applied per repo (an organisation could
use one ruleset for `gitops-*`).

| Setting | Reference value | Why |
|---|---|---|
| Required status checks | one per `releaseGuardrails` entry, named `<pipelinesAsCode.applicationName> / <gate>-` (`Glidepath / <gate>-`) | PaC names the check after its `application-name` and the PipelineRun `generateName`, which is `<gate>-` (see `wait-for-release-guardrails` and [github-app.md](github-app.md)) |
| Check's `integration_id` | fan-out (the default): `4461953` (the lab's Pipelines as Code GitHub App; `--integration-id` for another install's). Orchestrated (`--mode orchestrated`): the platform GitHub App's id, `--platform-app-id` or `GLIDEPATH_PLATFORM_APP_ID` (the script refuses without it; no id is kept in the repository) | only that app's check counts; a look-alike status from anything else is ignored. The check names are the same in both modes |
| The agent gate (C-7) | with `agentGates.clearanceChecks` on (and a `clearanceUrl`): `Clearance / agent-identity` and `Clearance / agent-scope`, `integration_id` = `agentGates.clearanceAppId` (`--clearance-app-id`). Otherwise `Glidepath / agent-gates-` under the PaC App's id | the Clearance GitHub App posts those two check runs itself, under its own name and App id, not Glidepath's. The script refuses to build the ruleset without the id: a required check no App reports blocks every PR ([agent-gates.md](agent-gates.md)) |
| Require a pull request | yes; **2 approvals normally**, 0 in the lab | the human gate. `require_last_push_approval` only matters when approvals > 0 |
| `strict_required_status_checks_policy` | `false` | the gates run on the PR head commit; the branch need not be up to date |
| `do_not_enforce_on_create` | `true` | a brand-new branch is not blocked before its first checks |
| Restrict deletion, block force pushes | yes | the release history is the audit trail |
| Bypass actors | none | see "Problems found" |

The detective control that complements it: `pull-request-merged.yaml` (check `bypass-check-`) runs when a PR closes and
flags a merge that did not have every required check green. It is the only control on a plan where the ruleset cannot be
enforced.

## Alongside Airframe's base ruleset

**On a Hangar install** Airframe's app compositions already create a ruleset named `airframe-default-branch` on both
repositories of every app, the source repository and `gitops-<app>`, as soon as the repository's starter files are
written. It targets the default branch and is active; it requires changes by pull request (zero required approvals, so
the person who opened a pull request may merge it), blocks force-pushes and blocks deletion of the branch. The GitHub Apps
listed in the cluster registry's `scm.rulesetBypassApps` may bypass it (as integrations, always); with that list empty
nothing can, so every App that writes straight to a default branch (the platform App, see "Problems found" items 3 and 4
below) has to be listed there. See Airframe's
[architecture notes](https://github.com/jfillman/airframe/blob/main/docs/admin/architecture.md) for how it is rendered.

GitHub applies every active ruleset on a branch together, so on a gitops repository Airframe's ruleset and `Glidepath
Guardrail Checks` stack: Airframe's says "by pull request, no force-push, no deletion", Glidepath's adds "and these checks
must pass". Airframe does **not** create the guardrail ruleset, and Glidepath cannot (it holds no Administration
permission, [security.md](security.md)). It stays a manual step: run `hack/apply-guardrail-ruleset.sh` for the repository
after its onboarding resync has merged, as in "Applying it" below.

**A standalone Glidepath install, without Airframe,** gets no base ruleset. Keep the pull-request rule in the guardrail
ruleset as the table above has it; nothing in the script changes.

## Plan requirement

Rulesets (and branch protection) on **private** repositories need a paid GitHub plan; on the free plan the API answers
`403 Upgrade to GitHub Pro or make this repository public`, and a ruleset created in the UI is not in effect. The lab in
which this was built is on the free plan: the ruleset exists as the reference architecture and is not enforced.

## Problems found in the audit (2026-09-27)

These are invisible while the ruleset is not enforced and would surface the day it is.

1. **The required checks assume every PR is a release PR.** *Fixed by CG-8 (2026-11-28): every gate fires on every PR to
   `main` and the classifier reports n/a for a PR that changes nothing deployable. It reaches a repo through the next helm
   upgrade and a resync PR (`onboarding-mechanics.md`); re-run `hack/apply-guardrail-ruleset.sh` only after every gitops
   repo's resync has merged. The text below is the audit's finding.* Every gate's `on-cel-expression` is
   `head.ref.startsWith("release-")`, so on any other PR (an onboarding-resync PR, a Tower Config PR, a hand edit, a
   seed PR) eight of the nine required checks are never created, and a required check that never reports blocks the
   merge forever. `values` runs on any PR that touches a `values.yaml`, so it is missing from a `.tekton`-only or
   `configmap/`-only PR too. Fix options: run every gate on every PR to `main` and have it pass immediately when the
   PR is not a release (one small pod per gate), or accept that non-release PRs need an admin bypass. A ruleset cannot
   condition on the head branch, so it cannot be solved in the ruleset alone.
2. **`update` and `creation` rules with no bypass actors.** "Restrict updates" stops every update to the default branch
   that is not from a bypass actor, and pull-request merges are updates; it makes the pull-request rule pointless and
   likely blocks merging entirely. The generated ruleset omits both. (If your export includes them, remove them and
   re-test; this needs confirming on a plan where the ruleset is enforced.)
3. **Bots write straight to the default branch.** The `ApplicationEnvironment` composition commits the bootstrap
   `values.yaml` (and, once built, `configmap/kustomization.yaml`) to `gitops-<app>` through provider-github, not through a
   PR, and the ruleset's pull-request rule would refuse it. The GitHub App or token those writes use must be a bypass
   actor (`--bypass-app-id`), scoped as narrowly as GitHub allows. `--bypass-app-id` configures only this guardrail ruleset:
   on a Hangar install, also list that App in `scm.rulesetBypassApps`, because Airframe's `airframe-default-branch` ruleset
   admits only the Apps in that list.
4. **App repos are not covered, on purpose.** Ground environments are edited by direct commits to the app repo's
   `main` (the self-service tier), so nothing enforces a check on them. Only the gitops repos are gated. On a Hangar
   install Airframe's `airframe-default-branch` ruleset does cover the app repo and requires a pull request there, so a
   direct commit now needs a bypass actor: the platform App that the Ground `deploy-manifests` Task writes the release
   file with must be listed in `scm.rulesetBypassApps`, or that deploy is refused at the ref update; a person's direct
   edit of a Ground environment needs a pull request. The Task itself still commits directly, not by pull request.
5. **`require_extra_approval_for_unattributed_changes`** appears in the export; it is a newer GitHub option and is not
   emitted by the generator (it defaults sensibly).

## Applying it

Moving a cluster from `agent-gates-` to Clearance's App: apply the new ruleset **before** the onboarding resync removes
`.tekton/pull-request-agent-gates.yaml` from the repos, so the old check is never required while nothing reports it
([agent-gates.md](agent-gates.md#migration)). App repos use `hack/apply-agent-gates-ruleset.sh -f <values> <owner>/<app>`.

```bash
hack/apply-guardrail-ruleset.sh --dry-run --approvals 0 <owner>/gitops-flight-api     # inspect
hack/apply-guardrail-ruleset.sh --approvals 2 --bypass-app-id <crossplane-app-id> <owner>/gitops-<app> ...
```

**Modes and the guard (GO-5).** `--mode fanout` (default) is the ruleset above. `--mode orchestrated --platform-app-id <id>` binds every
`Glidepath / <gate>-` check (and `image-promotion-` with promotion on) to the platform App, which posts them when the repository runs
`gates-` ([release-guardrails.md](release-guardrails.md#orchestrated-mode-gate-orchestration-go-3)); the Clearance checks keep the
Clearance App's id. Before anything is applied, **dry run included**, the script reads the repository's default branch `.tekton/` (GET calls
only) and refuses, exit 3 with the reasons, when those files cannot report what the ruleset would require:

| Refused | Because |
|---|---|
| orchestrated ruleset, per-gate files still on `main` | their checks come from the PaC App |
| orchestrated ruleset, no `pull-request-gates.yaml` | nothing posts the checks |
| fan-out ruleset, `pull-request-gates.yaml` on `main` | its checks come from the platform App |
| a required gate's file missing (fan-out) | the check would never report and would block every PR |
| a trigger that is not the shipped one (older than CG-8) | the check may not start on a PR |
| a default branch other than `main` | the gates start only on pull requests to `main`, so no check would report |
| a `generateName` that would name the check differently | the check would not be the required one |
| `.tekton/` unreadable, listing truncated, a file empty or short | fail closed: no answer is never "no files, fine" |

Every repository named is checked before the first is changed. There is no switch to skip the guard. The order for a repository is: merge its
resync PR (`gates.mode` change), then run the script in the new mode, back to back
([release-guardrails.md](release-guardrails.md#switching-modes-gatesmode)). The dry run prints the planned ruleset and writes nothing:

```bash
hack/apply-guardrail-ruleset.sh --dry-run --mode orchestrated --platform-app-id <platform-app-id> <owner>/gitops-<app>
```

`hack/apply-agent-gates-ruleset.sh` is for **app** repos, which keep `.tekton/pull-request-agent-gates.yaml` in both modes (`gates.mode`
changes the gitops repository only); a gitops repository's agent gate is part of its guardrail ruleset above. Pointed at a repository that
has `pull-request-gates.yaml` instead, it says so.

Re-run it whenever `releaseGuardrails` changes: it updates the ruleset by name. Adding a gate to the registry without
re-running it leaves the gate reporting but not required; removing one without re-running leaves every release PR
unmergeable. A gate whose entry has `required: false` (advisory, [release-guardrails.md](release-guardrails.md)) is
left out of the required status checks, and `-f <cluster values>` applies that cluster's `releaseGuardrailOverrides`
first, so the ruleset matches what the cluster's catalog renders:

```bash
hack/apply-guardrail-ruleset.sh --dry-run -f cluster-catalog-values.yaml <owner>/gitops-<app>   # the values the cluster's catalog Application passes
```

The ruleset is built per repository: for `<owner>/gitops-<app>`, a gate that file's `releaseGuardrailOverridesByApp`
makes advisory for `<app>` is left out of that repo's required status checks and kept for every other repo
([release-guardrails.md](release-guardrails.md#one-app-only-releaseguardrailoverridesbyapp-2026-10-28)).
