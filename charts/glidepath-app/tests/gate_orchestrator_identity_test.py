#!/usr/bin/env python3
"""Orchestrated gates, GO-3: the gate-orchestrator ServiceAccount of every -cicd namespace (templates/identity/gate-orchestrator.yaml).

It holds exactly: create, get, list, watch and patch on PipelineRuns, and get and create on the virtual classifications resource, in its own
namespace; nothing in any other; nothing else of the API (no update or delete, no taskruns or pods, no ConfigMap, no Secret, no token request,
no impersonation, no wildcard). No other account is bound to its Role, and no workload or trigger template runs as it. The namespace and the
account name are the ones glidepath-api (GATE_ORCHESTRATOR_SERVICE_ACCOUNTS) and the broker (gate-checks) look for.

Run:  python3 charts/glidepath-app/tests/gate_orchestrator_identity_test.py     (needs helm, pyyaml)
"""
import os
import re
import sys
import unittest

sys.path.insert(0, os.path.dirname(__file__))
import pipeline_least_privilege_test as lp   # noqa: E402

OWN = lp.OWN


class GateOrchestratorIdentity(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.docs = lp.app_docs()
        cls.sa = [d for d in cls.docs if d["kind"] == "ServiceAccount" and d["metadata"]["name"] == "gate-orchestrator"]

    def test_the_account_exists_once_in_the_apps_cicd_namespace(self):
        self.assertEqual(len(self.sa), 1)
        ns = self.sa[0]["metadata"]["namespace"]
        self.assertRegex(ns, r"^(app|infra)-[a-z0-9-]+-cicd$")
        self.assertEqual(ns, [d for d in self.docs if d["kind"] == "ServiceAccount" and d["metadata"]["name"] == "pipeline-runner"][0]["metadata"]["namespace"])
        self.assertEqual(self.sa[0].get("imagePullSecrets"), [{"name": "registry-credentials"}])
        self.assertIsNot(self.sa[0].get("automountServiceAccountToken"), False, "its pods use the account's own token (kubectl, classification)")

    def test_it_holds_exactly_the_rights_of_the_card(self):
        got = lp.Identities.per_namespace(self.docs, "gate-orchestrator")
        own = self.sa[0]["metadata"]["namespace"]
        self.assertEqual(set(got), {own}, "bound in no other namespace")
        self.assertEqual(got[own], {("tekton.dev", "pipelineruns", ("create", "get", "list", "patch", "watch"), ()),
                                    ("glidepath.hangar.io", "classifications", ("create", "get"), ())})

    def test_it_can_not_do_anything_else(self):
        rules = lp.rules_for(self.docs, "gate-orchestrator")
        self.assertTrue(rules)
        for res in ("pipelineruns",):
            for verb in ("create", "get", "list", "watch", "patch"):
                self.assertTrue(lp.allows(rules, "tekton.dev", res, verb), verb)
            for verb in ("update", "delete", "deletecollection", "*"):
                self.assertFalse(lp.allows(rules, "tekton.dev", res, verb), verb)
        for g, res, verb in (("tekton.dev", "taskruns", "create"), ("tekton.dev", "taskruns", "get"), ("tekton.dev", "pipelineruns/finalizers", "update"),
                             ("", "pods", "create"), ("", "pods", "get"), ("", "pods/exec", "create"), ("", "pods/log", "get"),
                             ("", "configmaps", "get"), ("", "configmaps", "list"), ("", "configmaps", "create"), ("", "configmaps", "patch"),
                             ("", "secrets", "get"), ("", "secrets", "list"), ("", "serviceaccounts/token", "create"), ("", "serviceaccounts", "impersonate"),
                             ("rbac.authorization.k8s.io", "rolebindings", "create"), ("glidepath.hangar.io", "refprotection", "get"), ("", "*", "*"),
                             ("tekton.dev", "*", "*")):
            self.assertFalse(lp.allows(rules, g, res, verb), "%s %s/%s" % (verb, g, res))
        for r in rules:
            for field in ("apiGroups", "resources", "verbs"):
                self.assertNotIn("*", r.get(field, []))
            self.assertFalse(r.get("nonResourceURLs"))

    def test_only_its_own_binding_reaches_the_role_and_nobody_else_gets_the_account(self):
        roles = [d for d in self.docs if d["kind"] == "Role" and d["metadata"]["name"] == "gate-orchestrator"]
        self.assertEqual(len(roles), 1)
        for b in self.docs:
            if b["kind"] in ("RoleBinding", "ClusterRoleBinding") and b["roleRef"]["name"] == "gate-orchestrator":
                self.assertEqual([(s["kind"], s["name"]) for s in b["subjects"]], [("ServiceAccount", "gate-orchestrator")])
        # no workload, Trigger or TriggerTemplate runs as it: only a PaC-started gates- run does (admission policy), never a template of this chart
        for d in self.docs:
            if d["kind"] in ("Job", "Deployment", "CronJob", "StatefulSet", "TriggerTemplate", "Trigger"):
                self.assertNotIn("gate-orchestrator", re.sub(r"cicd-gate-orchestrator", "", str(d)), d["metadata"]["name"])
        # the other task accounts keep their tables: nothing else gained a PipelineRun create
        for sa in ("pipeline-runner", "release-record-writer", "clearance-gate", "test-runner", "source-runner", "image-pusher"):
            self.assertFalse(lp.allows(lp.rules_for(self.docs, sa), "tekton.dev", "pipelineruns", "create"), sa)
            self.assertFalse(lp.allows(lp.rules_for(self.docs, sa), "tekton.dev", "pipelineruns", "patch"), sa)


if __name__ == "__main__":
    unittest.main()
