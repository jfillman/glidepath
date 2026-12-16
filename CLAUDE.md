# glidepath

Glidepath is Hangar's CI/CD engine: Tekton and Pipelines-as-Code, driven by one file per app, `cicd.yaml`. It
builds, gates, signs and releases (via a reviewed gitops pull request) and has an API that Tower and Autopilot call.

Hangar is an internal developer platform: a Crossplane control plane, Argo CD/GitOps delivery, a Backstage portal
(the Tower plugin plus the backstage app), the Glidepath CI/CD engine, Apron (installs it onto clusters), Airframe
(XRDs, compositions and the app chart) and Autopilot (bounded AI agent workloads).

Read `AGENTS.md` and `llms.txt` first (the contract, the rules for changing an app's `cicd.yaml`, what to verify).

## Layout

- `charts/` Helm charts: `glidepath-catalog` (Tekton tasks and pipelines), `glidepath-app` (per-app onboarding),
  `glidepath-control-plane`, `glidepath-env`, `glidepath-pr-preview-notify`, `conformance-sample`.
- `glidepath/` Go services: `api` (glidepath-api), `broker`, `dora-exporter`, `tekton-results-relay` (each has its own
  `go.mod`), and `sigstore` values.
- `schemas/` `cicd.schema.json` and its `cicd.meta.yaml`; `api/openapi.yaml`; `contract/` the generated contract.
- `tools/` `glidepath-validate`, `gen_contract.py`, `cicd_scope.py`; `catalog/` toolbox image and shell libs.
- `hack/` cluster scripts and `hack/ci/` CI helpers; `docs/user/`, `docs/admin/` guides.

## Build, test, lint

There is no Makefile. CI is path-filtered, one workflow per area in `.github/workflows/`; run the one for what you touched:

- API: `cd glidepath/api && go vet ./... && go test -race ./...` (`api-ci.yaml`); broker: `go vet ./... && go test
  ./...` in `glidepath/broker`, plus the release-state shell tests in `charts/glidepath-*/tests/` (`release-state-ci.yaml`).
- Contract and CLI: `python3 tools/gen_contract.py --check`, `python3 tools/test_glidepath_validate.py`,
  `tools/glidepath-validate docs/user/examples/*.yaml` (`contract-ci.yaml`).
- Charts: `helm lint charts/glidepath-app` and the `charts/*/tests/*_test.py` and `*_test.sh` files named in
  `app-chart-ci.yaml`, `catalog-ci.yaml`, `pipeline-identities-ci.yaml`, `signing-pki-ci.yaml`; `vap-compile-ci.yaml`
  runs `go test` in `hack/ci/vap-compile`. Render every template you touch with `helm template`.

## Releases and versioning

There are no release tags or GitHub Releases (the only tag is `pre-dag`); `CHANGELOG.md` has an `Unreleased` section
that new changes are added to. Chart versions in `Chart.yaml` are static. Images are built by CI on push to main:
`api-ci.yaml` (glidepath-api, bumps `apiImage`), `broker-image-ci.yaml` and `platform-images-ci.yaml` (immutable
`sha-<short>` tags committed back to `charts/glidepath-control-plane/values.yaml`).

## Rules

- Work from an approved spec (its status line says `approved` and gives the date). If your task does not trace to
  one, or the spec does not answer a question you need answered, stop and ask: open an issue in this repository
  labelled `needs-architect` with the question, what you checked and what you would do if you had to choose.
  Decisions that belong to the owner are labelled `needs-james`.
- One task, one pull request. Branch from `main`, never push to `main`, do not merge your own pull request. Follow
  CONTRIBUTING.md, including the sign-off where it asks for it (`git commit -s`).
- No hardcoded cluster names or GitHub owners in code or config: they are configuration.
- Clearance is a separate product. Use it only through its published images, charts, APIs and clients, at a pinned
  version. Never vendor its code or rely on an unpublished detail. Needing a change there goes to the architect.
- Say what is true: done means demonstrated by the acceptance criteria. Name checks you skipped or that fail, and
  separate what you verified from what you assume.
- This repository is public: no account ids, bucket names, real identifiers or business reasoning in files, commit
  messages, pull request text or issues.

## Gotchas

- `contract/glidepath-contract.json` is generated; after changing `schemas/cicd.schema.json`, `cicd.meta.yaml`,
  `releaseGuardrails` or `api/openapi.yaml`, run `python3 tools/gen_contract.py` and commit the result.
- The toolbox image bakes in `schemas/cicd.schema.json` and `catalog/lib`: `toolbox-image-ci.yaml` rebuilds it and raises
  `toolboxImage` in three `values.yaml` files after the merge. Do not edit those lines by hand.
- A red push to main means no image is built for that commit and the lab keeps the old one (`api-ci.yaml`).
- Do not touch `.tekton/` in an app repo; Glidepath generates it from `cicd.yaml`.
