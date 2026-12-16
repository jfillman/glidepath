#!/usr/bin/env python3
"""Orchestrated gates, GO-4: gates.mode and gates.parallelism of glidepath-app (docs/admin/release-guardrails.md, "Orchestrated mode").

  - fanout (the default, also unset and empty) renders the template ConfigMap byte for byte as the files on disk say, with no orchestrated file in it,
    and the whole render is identical whatever gates.parallelism says: nothing of the new mode leaks into it;
  - orchestrated renders pull-request-gates.yaml (parallelism in its `parallelism` param, default 3), keeps the eleven per-gate templates (a cloud
    app's pin-gate files are built from them) and names what the gitops repository receives in delivered.txt: gates + merged;
  - an unknown mode, a bad parallelism, and orchestrated without gitopsRepoProvenance: default_branch fail the render;
  - cicd.yaml cannot carry the setting (the schema refuses a `gates` key): it is the cluster's;
  - the gates- file's trigger is the one every per-gate template carries.

Run:  python3 charts/glidepath-app/tests/gates_mode_test.py     (needs helm, pyyaml)
"""
import json
import os
import re
import subprocess
import tempfile
import unittest

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
APP = os.path.join(ROOT, "charts", "glidepath-app")
TPL = os.path.join(APP, "files", "onboarding-templates")
CICD = {"apiVersion": "platform/v1", "kind": "PipelineConfig", "build": {"agent": "nodejs-20"},
        "deploy": {"environments": [{"name": "dev", "tier": "ground"}]}}
DEFAULT_BRANCH = ("--set", "pipelinesAsCode.gitopsRepoProvenance=default_branch")
GATES = ["agent-gates", "api-compat", "clearance-gate", "image-scan", "itsm", "policy-validation", "provenance", "qa", "sast", "sbom", "values"]


def render(*extra, only=None):
    with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as f:
        yaml.safe_dump(CICD, f)
        path = f.name
    try:
        args = ["helm", "template", "x", APP, "--namespace", "app-x-cicd", "-f", path, "-f",
                os.path.join(APP, "tests", "fixtures", "control-plane-values.yaml"), *extra]
        if only:
            args += ["--show-only", only]
        return subprocess.run(args, capture_output=True, text=True)
    finally:
        os.unlink(path)


def gitops_cm(*extra):
    p = render(*extra)
    assert p.returncode == 0, p.stderr
    cms = [d for d in yaml.safe_load_all(p.stdout) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "onboarding-templates-gitops-repo"]
    assert len(cms) == 1
    return cms[0]["data"]


def on_disk(sub):
    d = os.path.join(TPL, sub)
    return {n: open(os.path.join(d, n)).read() for n in sorted(os.listdir(d))}


class GatesMode(unittest.TestCase):
    def test_default_fanout_is_the_files_on_disk_and_nothing_else(self):
        want = on_disk("gitops-repo")
        self.assertEqual(sorted(want), sorted("pull-request-%s.yaml" % g for g in GATES + ["merged"]), "the eleven gates and merged")
        for extra in ((), ("--set", "gates.mode=fanout"), ("--set", "gates.mode="), ("--set", "gates.mode=fanout", "--set", "gates.parallelism=9")):
            got = gitops_cm(*extra)
            self.assertEqual(got, want, extra)
            self.assertNotIn("delivered.txt", got)
            self.assertNotIn("pull-request-gates.yaml", got)

    def test_fanout_render_does_not_depend_on_parallelism_or_the_mode_being_spelled(self):
        base = render().stdout
        self.assertGreater(len(base), 10000, "vacuous")
        for extra in (("--set", "gates.mode=fanout"), ("--set", "gates.parallelism=9"), ("--set", "gates.mode=fanout", "--set", "gates.parallelism=1")):
            self.assertEqual(render(*extra).stdout, base, extra)

    def test_orchestrated_adds_one_file_keeps_the_templates_and_lists_what_is_delivered(self):
        got = gitops_cm("--set", "gates.mode=orchestrated", *DEFAULT_BRANCH)
        disk = on_disk("gitops-repo")
        for n, text in disk.items():
            self.assertEqual(got[n], text, n)
        self.assertEqual(sorted(set(got) - set(disk)), ["delivered.txt", "pull-request-gates.yaml"])
        self.assertEqual(got["delivered.txt"].split(), ["pull-request-gates.yaml", "pull-request-merged.yaml"])
        for n in got["delivered.txt"].split():
            self.assertIn(n, got)
        self.assertTrue(got["pull-request-gates.yaml"].startswith("# BOILERPLATE"), "the marker the resync removes the file by when a repository goes back")

    def test_parallelism_reaches_the_pipelines_param(self):
        def param(*extra):
            run = yaml.safe_load(gitops_cm("--set", "gates.mode=orchestrated", *DEFAULT_BRANCH, *extra)["pull-request-gates.yaml"].replace("<APP_NAME>", "x")
                                 .replace("{{ repo_url }}", "r").replace("{{ revision }}", "v").replace("{{ pull_request_number }}", "1"))
            return {p["name"]: p["value"] for p in run["spec"]["params"]}["parallelism"]
        self.assertEqual(param(), "3")
        self.assertEqual(param("--set", "gates.parallelism=5"), "5")
        self.assertEqual(param("--set", "gates.parallelism=12"), "12")
        self.assertEqual(param("--set-string", "gates.parallelism=2"), "2")
        self.assertEqual(param("--set-json", "gates.parallelism=4"), "4")  # a float64, as a values file's numbers are

    def test_the_template_is_the_one_the_run_shape_policy_admits(self):
        run = yaml.safe_load(on_disk("gitops-repo-orchestrated")["pull-request-gates.yaml"].replace("<APP_NAME>", "x")
                             .replace("{{ repo_url }}", "r").replace("{{ revision }}", "v").replace("{{ pull_request_number }}", "1")
                             .replace("<GATES_PARALLELISM>", "3"))
        self.assertEqual(run["metadata"]["generateName"], "gates-")
        self.assertEqual(run["spec"]["taskRunTemplate"]["serviceAccountName"], "gate-orchestrator")
        self.assertEqual([p["name"] for p in run["spec"]["params"]], ["repo-url", "revision", "pr-number", "parallelism"])
        ann = run["metadata"]["annotations"]
        self.assertEqual(ann["pipelinesascode.tekton.dev/cancel-in-progress"], "true")
        # the same CG-8 trigger as every per-gate template
        sast = on_disk("gitops-repo")["pull-request-sast.yaml"]
        expr = re.search(r"^\s*pipelinesascode\.tekton\.dev/on-cel-expression: '(.*)'\s*$", sast, re.M).group(1)
        self.assertEqual(ann["pipelinesascode.tekton.dev/on-cel-expression"], expr)

    def test_bad_values_fail_the_render(self):
        for extra, msg in (
            (("--set", "gates.mode=gated"), "gates.mode is gated"),
            (("--set", "gates.mode=Orchestrated", *DEFAULT_BRANCH), "gates.mode is Orchestrated"),
            (("--set", "gates.mode=orchestrated"), "gitopsRepoProvenance"),
            (("--set", "gates.mode=orchestrated", "--set", "pipelinesAsCode.gitopsRepoProvenance=source"), "gitopsRepoProvenance"),
            (("--set", "gates.mode=orchestrated", *DEFAULT_BRANCH, "--set", "gates.parallelism=0"), "gates.parallelism"),
            (("--set", "gates.mode=orchestrated", *DEFAULT_BRANCH, "--set", "gates.parallelism=100"), "gates.parallelism"),
            (("--set", "gates.mode=orchestrated", *DEFAULT_BRANCH, "--set-string", "gates.parallelism=abc"), "gates.parallelism"),
            (("--set", "gates.parallelism=-1"), "gates.parallelism"),
            (("--set-json", "gates.parallelism=3.5"), "gates.parallelism is 3.5"),
            (("--set-json", "gates.parallelism=99.5"), "gates.parallelism is 99.5"),
        ):
            p = render(*extra)
            self.assertNotEqual(p.returncode, 0, extra)
            self.assertIn(msg, p.stderr, extra)

    def test_cicd_yaml_cannot_carry_gates(self):
        schema = json.load(open(os.path.join(ROOT, "schemas", "cicd.schema.json")))
        self.assertIs(schema.get("additionalProperties"), False)
        self.assertNotIn("gates", schema["properties"])


if __name__ == "__main__":
    unittest.main()
