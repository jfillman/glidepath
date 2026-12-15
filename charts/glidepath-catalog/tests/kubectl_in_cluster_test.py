#!/usr/bin/env python3
"""No kubectl flag in a task script or library that makes kubectl ignore the in-cluster config.

A pod has no kubeconfig. kubectl falls back to the pod's service account only when its client config equals the built-in default, and
--request-timeout (like --server or --token) makes it differ: kubectl then calls localhost:8080 and fails at once. With stderr hidden
that reads as "could not be read". 2026-12-15, on the lab: clearance-gate's wait-checks never waited for the other checks, and
gate-orchestrator could not have created a child. Bound the call from outside instead:

    timeout -k 2 15 kubectl get ...

Run:  python3 charts/glidepath-catalog/tests/kubectl_in_cluster_test.py
"""
import os
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
SCAN = ["charts", "catalog"]
SKIP_DIRS = {"tests", "__pycache__", "node_modules", ".git"}
SUFFIXES = (".yaml", ".yml", ".tpl", ".sh", ".py")


def findings(text):
    return [(i, line.strip()[:160]) for i, line in enumerate(text.splitlines(), 1)
            if "--request-timeout" in line and not line.strip().startswith("#")]


class KubectlInCluster(unittest.TestCase):
    def test_no_request_timeout_in_a_script_that_runs_in_a_pod(self):
        seen, bad = 0, []
        for top in SCAN:
            for dirpath, dirnames, filenames in os.walk(os.path.join(ROOT, top)):
                dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
                for n in filenames:
                    if n.endswith(SUFFIXES):
                        seen += 1
                        f = os.path.join(dirpath, n)
                        with open(f, encoding="utf-8") as fh:
                            bad += ["%s:%d: %s" % (os.path.relpath(f, ROOT), i, code) for i, code in findings(fh.read())]
        self.assertGreater(seen, 0)
        self.assertEqual(bad, [], "use `timeout -k 2 <seconds> kubectl ...`:\n  " + "\n  ".join(bad))

    def test_detector(self):
        self.assertTrue(findings("x=$(kubectl get pod --request-timeout=15s)"))
        self.assertFalse(findings("  # never --request-timeout\ntimeout -k 2 15 kubectl get pod"))


if __name__ == "__main__":
    unittest.main()
