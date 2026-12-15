#!/usr/bin/env python3
"""Tests for the cicd-pac-metadata admission policy (gate orchestration GO-3, S-2 c): only Pipelines-as-Code sets
pipelinesascode.tekton.dev/ labels and annotations on a PipelineRun in a -cicd namespace.

Renders the chart and evaluates the policy's own CEL (matchConditions, variables, validations) with cel-python, through the helpers of
record_policies_test.py. hack/ci/vap-compile compiles the same expressions under the API server's checker.

Run:  python3 charts/glidepath-control-plane/tests/pac_metadata_policy_test.py     (needs helm, pyyaml, cel-python)
"""
import copy
import unittest

import record_policies_test as rp

PAC = "system:serviceaccount:tekton-pipelines:pipelines-as-code-controller"
WATCHER = "system:serviceaccount:tekton-pipelines:pipelines-as-code-watcher"
TEKTON = "system:serviceaccount:tekton-pipelines:tekton-pipelines-controller"
TRIGGER = rp.user("pipeline-trigger")
P = "pipelinesascode.tekton.dev/"
NS = rp.NS


def run(labels=None, annotations=None, extra=None):
    md = {"name": "gates-abc"}
    if labels is not None:
        md["labels"] = labels
    if annotations is not None:
        md["annotations"] = annotations
    md.update(extra or {})
    return {"apiVersion": "tekton.dev/v1", "kind": "PipelineRun", "metadata": md, "spec": {"pipelineRef": {"name": "x"}}}


# What PaC puts on a run it starts (labels and annotations, as cicd-run-shape reads them).
PAC_LABELS = {P + "url-org": "o", P + "pull-request": "7", P + "state": "started", "app.kubernetes.io/managed-by": "pipelines-as-code"}
PAC_ANNS = {P + "sha": "a" * 40, P + "repo-url": "https://github.com/o/r", P + "event-type": "pull_request", "chains.tekton.dev/signed": "true"}


class PacMetadata(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        docs = rp.render()
        cls.pol = next(d for d in docs if d["kind"] == "ValidatingAdmissionPolicy" and d["metadata"]["name"] == "cicd-pac-metadata")
        cls.bind = next(d for d in docs if d["kind"] == "ValidatingAdmissionPolicyBinding" and d["metadata"]["name"] == "cicd-pac-metadata")
        cls.spec = cls.pol["spec"]

    def ev(self, obj, old=None, user=TRIGGER, namespace=NS, operation=None):
        return rp.evaluate(self.spec, obj, old=old, username=user, namespace=namespace, operation=operation)

    def admitted(self, obj, old=None, **kw):
        self.assertEqual(self.ev(obj, old, **kw), [], kw)

    def refused(self, obj, old=None, **kw):
        out = self.ev(obj, old, **kw)
        self.assertIsInstance(out, list)
        self.assertEqual(len(out), 1, (kw, out))
        self.assertIn("only Pipelines-as-Code", out[0])

    # --- create ---
    def test_trigger_create_with_a_pac_label_is_refused(self):
        self.refused(run(labels={P + "pull-request": "7"}))
        self.refused(run(labels={"a": "b", P + "state": "started"}), user=TRIGGER)

    def test_trigger_create_with_a_pac_annotation_is_refused(self):
        self.refused(run(annotations={P + "sha": "a" * 40}))

    def test_pac_runs_are_admitted(self):
        self.admitted(run(PAC_LABELS, PAC_ANNS), user=PAC)

    def test_create_without_pac_metadata_is_admitted_for_everyone(self):
        for u in (TRIGGER, rp.user("pipeline-runner"), "system:serviceaccount:platform-system:glidepath-api", "kubernetes-admin", PAC):
            self.admitted(run(), user=u)
            self.admitted(run({"hangar.io/app": "x", "tekton.dev/pipeline": "p"}, {"glidepath.io/origin-ref": "main", "x.pipelinesascode.tekton.dev/y": "1"}), user=u)
            self.admitted(run({"pipelinesascode.tekton.dev": "bare-domain-is-not-the-prefix"}), user=u)

    def test_nobody_but_the_pac_controller_creates_one(self):
        obj = run(PAC_LABELS, PAC_ANNS)
        for u in (WATCHER, TEKTON, TRIGGER, rp.user("pipeline-runner"), "system:serviceaccount:platform-system:glidepath-api",
                  "system:serviceaccount:platform-system:cdevents-broker", "kubernetes-admin", ""):
            self.refused(obj, user=u)

    # --- update ---
    def test_others_adding_changing_or_removing_pac_metadata_is_refused(self):
        old = run(PAC_LABELS, PAC_ANNS)
        for u in (TRIGGER, "system:serviceaccount:platform-system:glidepath-api", "kubernetes-admin", rp.user("pipeline-runner")):
            # add a label and an annotation to a run without any
            self.refused(run({P + "pull-request": "9"}), run(), user=u)
            self.refused(run(annotations={P + "sha": "b" * 40}), run(), user=u)
            # change a value
            for key in PAC_LABELS:
                if key.startswith(P):
                    new = copy.deepcopy(old)
                    new["metadata"]["labels"][key] = "forged"
                    self.refused(new, old, user=u)
            for key in PAC_ANNS:
                if key.startswith(P):
                    new = copy.deepcopy(old)
                    new["metadata"]["annotations"][key] = "forged"
                    self.refused(new, old, user=u)
            # remove one, or all, or the whole map
            for key in PAC_LABELS:
                if key.startswith(P):
                    new = copy.deepcopy(old)
                    del new["metadata"]["labels"][key]
                    self.refused(new, old, user=u)
            for key in PAC_ANNS:
                if key.startswith(P):
                    new = copy.deepcopy(old)
                    del new["metadata"]["annotations"][key]
                    self.refused(new, old, user=u)
            self.refused(run({"app.kubernetes.io/managed-by": "pipelines-as-code"}, {"chains.tekton.dev/signed": "true"}), old, user=u)
            self.refused(run(), old, user=u)

    def test_pac_controller_watcher_and_tekton_controller_may_update_them(self):
        old = run(PAC_LABELS, PAC_ANNS)
        for u in (PAC, WATCHER, TEKTON):
            new = copy.deepcopy(old)
            new["metadata"]["labels"][P + "state"] = "completed"
            new["metadata"]["annotations"][P + "state"] = "completed"
            new["metadata"]["annotations"][P + "log-url"] = "https://logs.example/1"
            self.admitted(new, old, user=u)
            self.admitted(run(), old, user=u)

    def test_the_queue_hand_off_of_the_watcher(self):
        # With a concurrency limit PaC creates the run pending and queued; the watcher clears spec.status and sets state started.
        queued = run({**PAC_LABELS, P + "state": "queued"}, {**PAC_ANNS, P + "state": "queued"})
        queued["spec"]["status"] = "PipelineRunPending"
        started = copy.deepcopy(queued)
        started["metadata"]["labels"][P + "state"] = "started"
        started["metadata"]["annotations"][P + "state"] = "started"
        del started["spec"]["status"]
        self.admitted(queued, user=PAC)
        self.admitted(started, queued, user=WATCHER)
        self.refused(started, queued, user=TRIGGER)

    def test_unrelated_updates_of_a_pac_run_pass_for_every_identity(self):
        old = run(PAC_LABELS, PAC_ANNS, {"finalizers": ["chains.tekton.dev/pipelinerun"], "resourceVersion": "1"})
        patches = []
        cancel = copy.deepcopy(old)
        cancel["spec"]["status"] = "CancelledRunFinally"                        # glidepath-api cancel, PaC /cancel
        patches.append(cancel)
        fin = copy.deepcopy(old)
        fin["metadata"]["finalizers"] = ["chains.tekton.dev/pipelinerun", "results.tekton.dev/pipelinerun"]   # Chains, Tekton Results
        patches.append(fin)
        own = copy.deepcopy(old)
        own["metadata"]["ownerReferences"] = [{"apiVersion": "tekton.dev/v1", "kind": "PipelineRun", "name": "p", "uid": "u"}]
        patches.append(own)
        stall = copy.deepcopy(old)
        stall["metadata"]["labels"]["hangar.io/stall-alerted"] = "true"         # stalled-pipeline-detector
        patches.append(stall)
        res = copy.deepcopy(old)
        res["metadata"]["annotations"]["results.tekton.dev/record"] = "r"       # Tekton Results
        res["metadata"]["labels"]["tekton.dev/pipeline"] = "gates"              # Tekton controller
        patches.append(res)
        status = copy.deepcopy(old)
        status["status"] = {"conditions": [{"type": "Succeeded", "status": "True"}]}
        patches.append(status)
        for u in (TRIGGER, PAC, WATCHER, TEKTON, "system:serviceaccount:platform-system:glidepath-api",
                  "system:serviceaccount:platform-system:stalled-pipeline-detector", "system:serviceaccount:kube-system:generic-garbage-collector",
                  "system:serviceaccount:tekton-pipelines:tekton-chains-controller", "system:serviceaccount:tekton-pipelines:tekton-results-watcher",
                  "kubernetes-admin"):
            for new in patches:
                self.admitted(new, old, user=u)

    def test_a_forged_run_already_carrying_keys_cannot_be_given_more(self):
        # An existing pre-policy run with a forged label stays patchable for unrelated fields, but adding or changing the key is refused.
        old = run({P + "pull-request": "7"})
        self.admitted(run({P + "pull-request": "7", "x": "y"}), old, user=TRIGGER)
        self.refused(run({P + "pull-request": "8"}), old, user=TRIGGER)
        self.refused(run({P + "pull-request": "7", P + "state": "started"}), old, user=TRIGGER)

    # --- scope and robustness ---
    def test_only_cicd_namespaces_and_only_pipelineruns_create_and_update(self):
        obj = run(PAC_LABELS)
        for ns in ("platform-catalog", "app-sample-prod", "app-sample-cicd-extra", "kube-system", "tekton-pipelines", ""):
            self.assertIsNone(self.ev(obj, namespace=ns), ns)
        self.assertIsNotNone(self.ev(obj, namespace="infra-tools-cicd"))
        rr = self.spec["matchConstraints"]["resourceRules"]
        self.assertEqual(len(rr), 1)
        self.assertEqual(rr[0]["resources"], ["pipelineruns"])
        self.assertEqual(rr[0]["operations"], ["CREATE", "UPDATE"])
        self.assertEqual(rr[0]["apiGroups"], ["tekton.dev"])

    def test_sparse_objects_do_not_raise(self):
        for md in ({}, {"labels": {}}, {"annotations": {}}, {"labels": {}, "annotations": {}}, {"name": "n"}):
            obj = {"apiVersion": "tekton.dev/v1", "kind": "PipelineRun", "metadata": md}
            self.admitted(obj, user=TRIGGER)
            self.admitted(obj, obj, user=TRIGGER)
        for obj in ({}, {"spec": {}}, {"metadata": {}}):
            for u in (TRIGGER, PAC, ""):
                self.assertIsInstance(self.ev(obj, user=u), list)
                self.assertIsInstance(self.ev(obj, obj, user=u), list)
        # no userInfo at all
        self.assertEqual(rp.evaluate(self.spec, run(), username="", namespace=NS), [])

    def test_binding_and_identities_come_from_values(self):
        self.assertEqual(self.bind["spec"]["validationActions"], ["Deny"])
        self.assertNotIn("annotations", self.bind["metadata"])
        docs = rp.render("--set", "cicdRunAdmission.pacMetadataActions={Audit}",
                         "--set", "cicdRunAdmission.pacControllerUser=system:serviceaccount:x:pc",
                         "--set", "cicdRunAdmission.pacWatcherUser=system:serviceaccount:x:pw",
                         "--set", "cicdRunAdmission.tektonControllerUser=system:serviceaccount:x:tc")
        b = next(d for d in docs if d["kind"] == "ValidatingAdmissionPolicyBinding" and d["metadata"]["name"] == "cicd-pac-metadata")
        self.assertEqual(b["spec"]["validationActions"], ["Audit"])
        self.assertIn("NOT ENFORCING", b["metadata"]["annotations"]["glidepath.io/enforcement"])
        pol = next(d for d in docs if d["kind"] == "ValidatingAdmissionPolicy" and d["metadata"]["name"] == "cicd-pac-metadata")["spec"]
        for u, ok in (("system:serviceaccount:x:pc", True), ("system:serviceaccount:x:pw", False), (PAC, False)):
            r = rp.evaluate(pol, run(PAC_LABELS), username=u, namespace=NS)
            self.assertEqual(r == [], ok, u)
        old = run(PAC_LABELS)
        new = copy.deepcopy(old)
        new["metadata"]["labels"][P + "state"] = "x"
        for u, ok in (("system:serviceaccount:x:pc", True), ("system:serviceaccount:x:pw", True), ("system:serviceaccount:x:tc", True), (WATCHER, False)):
            self.assertEqual(rp.evaluate(pol, new, old=old, username=u, namespace=NS) == [], ok, u)

    def test_disabled_renders_nothing(self):
        docs = rp.render("--set", "cicdRunAdmission.enabled=false")
        self.assertEqual([d for d in docs if d.get("metadata", {}).get("name") == "cicd-pac-metadata"], [])


if __name__ == "__main__":
    unittest.main()
