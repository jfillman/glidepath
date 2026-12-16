# The toolbox image

Nearly every pipeline step, hook Job and CronJob of Glidepath runs in one image, `glidepath-toolbox`
(`catalog/toolbox/Dockerfile`). It holds the command line tools the steps call, the shared shell libraries from `catalog/lib`,
the build agent list (`build-agents.env`) and `schemas/cicd.schema.json`.

A change to any of these files does nothing on a cluster until the image is rebuilt and `toolboxImage` names the new one.
`.github/workflows/toolbox-image-ci.yaml` does both.

## What CI does

| When | What |
|---|---|
| A pull request changes `catalog/toolbox`, `catalog/lib` or `schemas/cicd.schema.json` | Builds the image on amd64 and arm64 machines and runs `catalog/toolbox/smoke-test.sh` in it. The run's summary lists the tool and package versions that differ from the pinned image. |
| The change is merged to `main` | Builds and pushes both architectures, runs the smoke test on what was pushed, and commits `sha-<commit>@sha256:<digest>` to `toolboxImage` in `charts/glidepath-catalog`, `charts/glidepath-app` and `charts/glidepath-control-plane`. A run for an older commit never replaces a newer pin. |

Between the merge and that commit, the pipelines still run the old image. A new `cicd.yaml` field or build agent works only after it.

If the smoke test fails on `main`, nothing is pinned and the clusters keep the image they have.

## First use

The workflow pushes with the run's own `GITHUB_TOKEN`. A package that was first pushed by hand does not accept that: open the
package's settings, "Manage Actions access", add the repository and give it the **Write** role. The package must also be public,
because the pipeline pods pull it without credentials.

## Going back to an earlier image

1. Find the earlier value: `git log -p -- charts/glidepath-catalog/values.yaml`. The last image built by hand is
   `ghcr.io/jfillman/glidepath-toolbox:2026-10-31-checks-only@sha256:4743f3a97b9d53609d819c9ae3cb35fcb293a7f2bc176bc986e137f899cfec01`.
2. Wait until no `toolbox-image-ci` run is pending on `main`, or cancel it: a run that is still going would set its own image again.
3. Set `toolboxImage` to it in all three `values.yaml` files, in one pull request.
4. If the cause is a change in `catalog/toolbox`, `catalog/lib` or the schema, revert that change in the same pull request. The merge
   then builds a new image from the reverted files and pins it.

A pull request that changes only the three `values.yaml` lines does not start the workflow, so the older pin stays until one of the
files above changes again.
