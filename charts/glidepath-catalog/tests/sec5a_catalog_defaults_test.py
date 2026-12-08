#!/usr/bin/env python3
"""SEC-5a: the catalog stops needing ConfigMap writes from pipeline-runner (glidepath#315).

1. The defaults: promotion.gateLedger.writer is api and gateReports.transport is log, with and without the keys set at
   all (the helper's own fallback), and the old behaviour (direct, configmap) is still one value away.
2. release-outcome-notify and release-rollback-notify contain itsm-close / itsm-close-rolled-back whatever itsm.provider
   is (none, servicenow, webhook), each guarded by a `when` that is false for none and true for the other two, and the
   Task they name (itsm-change) is rendered in every case: Tekton resolves every taskRef of a run, Skipped or not.

Needs helm and pyyaml.   Run:  python3 charts/glidepath-catalog/tests/sec5a_catalog_defaults_test.py
"""
import os
import subprocess
import unittest

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
CATALOG = os.path.join(ROOT, "charts", "glidepath-catalog")
VALUES = os.path.join(CATALOG, "tests", "values.example.yaml")

PROVIDERS = {
    "none": [],
    "servicenow": ["--set", "itsm.provider=servicenow", "--set", "itsm.servicenow.instanceUrl=https://example.service-now.com"],
    "webhook": ["--set", "itsm.provider=webhook", "--set", "itsm.webhook.url=https://itsm.example/hook"],
}
CLOSE = {"release-outcome-notify": "itsm-close", "release-rollback-notify": "itsm-close-rolled-back"}


# The promotion-ready step (the gate ledger writer) renders only with promotion on.
PROMOTION = ["--set", "promotion.enabled=true", "--set", "promotion.pinDigest=true", "--set", "registries.flight.namespace=flight-example"]


def promotion_ready(tasks):
    steps = {s["name"]: s for s in tasks["comment-pr-check-result"]["spec"]["steps"]}
    return steps["promotion-ready"]["script"]


def render(*args, show=None):
    cmd = ["helm", "template", "c", CATALOG, "-f", VALUES, *args]
    if show:
        cmd += ["--show-only", show]
    r = subprocess.run(cmd, capture_output=True, text=True)
    return r


def docs(*args):
    r = render(*args)
    assert r.returncode == 0, r.stderr
    return [d for d in yaml.safe_load_all(r.stdout) if d]


class Defaults(unittest.TestCase):
    def test_values_yaml_defaults(self):
        v = yaml.safe_load(open(os.path.join(CATALOG, "values.yaml")))
        self.assertEqual(v["promotion"]["gateLedger"]["writer"], "api")
        self.assertEqual(v["gateReports"]["transport"], "log")

    def test_the_helpers_fall_back_to_the_same_defaults(self):
        # Keys removed from the values: the helpers' own fallback decides, and it must agree with values.yaml.
        # The two renders (keys set to the defaults, keys unset) must be byte for byte the same.
        # Promotion on, so the gate ledger step renders; only the writer key is unset (gateLedger and its apiUrl stay), so the
        # writer fallback is exercised independently of values.yaml.
        with_keys = render(*PROMOTION, "--set", "promotion.gateLedger.writer=api", "--set", "gateReports.transport=log")
        no_keys = render(*PROMOTION, "--set", "promotion.gateLedger.writer=null", "--set", "gateReports=null")
        self.assertEqual(with_keys.returncode, 0, with_keys.stderr)
        self.assertEqual(no_keys.returncode, 0, no_keys.stderr)
        self.assertEqual(with_keys.stdout, no_keys.stdout)

    def test_default_render_writes_no_gate_configmap_and_never_patches_the_ledger(self):
        d = {t["metadata"]["name"]: t for t in docs(*PROMOTION) if t["kind"] == "Task"}
        for name in ("api-compat-gate", "policy-validation-gate"):
            script = "\n".join(s.get("script", "") for s in d[name]["spec"]["steps"])
            self.assertNotIn('kubectl create configmap "gate-report-', script, name)
            self.assertIn("gate_report_emit", script, name)
        cp = promotion_ready(d)
        self.assertNotIn("kubectl patch configmap", cp)
        self.assertIn("gate-verdict", cp)

    def test_the_old_behaviour_is_one_value_away(self):
        d = {t["metadata"]["name"]: t for t in docs(*PROMOTION, "--set", "promotion.gateLedger.writer=direct", "--set", "gateReports.transport=configmap")
             if t["kind"] == "Task"}
        script = "\n".join(s.get("script", "") for s in d["api-compat-gate"]["spec"]["steps"])
        self.assertIn('kubectl create configmap "gate-report-', script)
        self.assertIn("kubectl patch configmap", promotion_ready(d))


class CloseTasks(unittest.TestCase):
    def test_both_pipelines_always_contain_their_close_task_with_a_provider_guard(self):
        for provider, args in PROVIDERS.items():
            with self.subTest(provider=provider):
                ds = docs(*args)
                pipelines = {d["metadata"]["name"]: d for d in ds if d["kind"] == "Pipeline"}
                tasks = {d["metadata"]["name"] for d in ds if d["kind"] == "Task"}
                for pname, tname in CLOSE.items():
                    by_name = {t["name"]: t for t in pipelines[pname]["spec"]["tasks"]}
                    self.assertIn(tname, by_name, f"{pname} lacks {tname} with provider {provider}")
                    t = by_name[tname]
                    self.assertEqual(t.get("onError"), "continue")
                    when = t.get("when") or []
                    self.assertEqual(len(when), 1, f"{pname}/{tname} needs exactly one when guard")
                    # The guard is a plain `in ["true"]` on the catalog's own change-management decision: true for a
                    # provider, false (Skipped) for none.
                    self.assertEqual(when[0]["operator"], "in")
                    self.assertEqual(when[0]["values"], ["true"])
                    self.assertEqual(when[0]["input"], "false" if provider == "none" else "true")
                    # Tekton resolves the taskRef of a Skipped task too: the Task must exist.
                    ref = {p["name"]: p["value"] for p in t["taskRef"]["params"]}
                    self.assertEqual(ref["name"], "itsm-change")
                    self.assertIn("itsm-change", tasks, f"itsm-change not rendered with provider {provider}")

    def test_nothing_else_in_the_pipelines_changed_shape(self):
        # The other tasks of the two Pipelines are unchanged, and the close task is last, as before.
        for provider, args in PROVIDERS.items():
            ds = docs(*args)
            pipelines = {d["metadata"]["name"]: d for d in ds if d["kind"] == "Pipeline"}
            self.assertEqual([t["name"] for t in pipelines["release-rollback-notify"]["spec"]["tasks"]],
                             ["notify-backstage", "itsm-close-rolled-back"], provider)
            self.assertEqual([t["name"] for t in pipelines["release-outcome-notify"]["spec"]["tasks"]][-1], "itsm-close", provider)

    def test_the_provider_gates_and_lifecycle_tasks_are_still_provider_only(self):
        none = docs()
        names = lambda ds, k: {d["metadata"]["name"] for d in ds if d["kind"] == k}
        self.assertNotIn("itsm-gate", names(none, "Task"))
        bm = {t["name"] for d in none if d["kind"] == "Pipeline" and d["metadata"]["name"] == "bypass-merge-check" for t in d["spec"]["tasks"]}
        self.assertNotIn("itsm-implement", bm)


if __name__ == "__main__":
    unittest.main()
