#!/usr/bin/env python3
"""Orchestrated gates, GO-3 (specs/glidepath-gate-orchestration, S-2 b): the admission policies of templates/admission/cicd-gate-children.yaml
and the gate-orchestrator entry of cicd-run-shape, evaluated with a real CEL implementation over fixtures.

  cicd-gate-children               a run created or updated by gate-orchestrator: created Pending, a catalog gate Pipeline, one controlling gates-
                                   owner, run as pipeline-runner, no PaC or glidepath.io marks; updated only on a gate child, only spec.status
  cicd-gate-orchestrator-account   a run that names the account is the PaC-started gate-orchestrator Pipeline's
  cicd-gate-orchestrator-workloads a TaskRun or pod that names the account is made by the Tekton controller
  cicd-run-shape                   the gates- run of a pull request may run as gate-orchestrator, and as nothing else

Run:  python3 charts/glidepath-control-plane/tests/gate_children_admission_test.py     (needs helm, pyyaml, cel-python)
"""
import copy
import os
import subprocess
import unittest

import celpy
import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
CHART = os.path.join(ROOT, "charts", "glidepath-control-plane")
VALUES = os.path.join(CHART, "tests", "values.example.yaml")
CATALOG = os.path.join(ROOT, "charts", "glidepath-catalog")
PAC = "system:serviceaccount:tekton-pipelines:pipelines-as-code-controller"
TEKTON = "system:serviceaccount:tekton-pipelines:tekton-pipelines-controller"
NS = "app-sample-cicd"
ORCH = "system:serviceaccount:%s:gate-orchestrator" % NS
TRIGGER = "system:serviceaccount:%s:pipeline-trigger" % NS
ENV = celpy.Environment()
SHA = "b01565a54f78f0f28d13ec2a2fca114b3f9b3569"
REPO = "https://github.com/o/gitops-sample"
VCT = {"metadata": {"creationTimestamp": None}, "spec": {"accessModes": ["ReadWriteOnce"], "resources": {"requests": {"storage": "1Gi"}}}, "status": {}}


def helm(*args):
    r = subprocess.run(["helm", "template", "x", *args], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return [d for d in yaml.safe_load_all(r.stdout) if d]


def cel(expr, act):
    return ENV.program(ENV.compile(" ".join(expr.split()))).evaluate(act)


def evaluate(policy, obj, user, old=None, namespace=NS, version="v1", operation="CREATE"):
    """None when the policy does not apply, else the messages of the validations that fail."""
    request = {"userInfo": {"username": user}, "namespace": namespace, "operation": operation, "resource": {"version": version}}
    act = {"object": celpy.json_to_cel(obj), "oldObject": celpy.json_to_cel(old if old is not None else {}),
           "request": celpy.json_to_cel(request), "variables": celpy.json_to_cel({})}
    for mc in policy["matchConditions"]:
        if not cel(mc["expression"], act):
            return None
    variables = {}
    for v in policy.get("variables", []):
        variables[v["name"]] = cel(v["expression"], act)
        act["variables"] = celpy.celtypes.MapType({celpy.celtypes.StringType(k): x for k, x in variables.items()})
    return [val["message"] for val in policy["validations"] if not cel(val["expression"], act)]


def ref(name):
    return {"resolver": "cluster", "params": [{"name": "kind", "value": "pipeline"}, {"name": "name", "value": name},
                                              {"name": "namespace", "value": "platform-catalog"}]}


def owner(name="gates-abcde", **kw):
    return dict({"apiVersion": "tekton.dev/v1", "kind": "PipelineRun", "name": name, "uid": "11111111-2222-3333-4444-555555555555",
                 "controller": True}, **kw)


def child(gate="sast", **spec):
    p = [{"name": "repo-url", "value": REPO}, {"name": "revision", "value": SHA}, {"name": "pr-number", "value": "17"}]
    s = {"pipelineRef": ref(gate + "-check"), "params": p, "status": "PipelineRunPending",
         "taskRunTemplate": {"serviceAccountName": "pipeline-runner"}}
    s.update(spec)
    s = {k: v for k, v in s.items() if v is not None}
    return {"apiVersion": "tekton.dev/v1", "kind": "PipelineRun",
            "metadata": {"generateName": "gates-abcde-%s-" % gate, "labels": {"hangar.io/gate": gate}, "ownerReferences": [owner()]}, "spec": s}


def with_status(obj, status):
    o = copy.deepcopy(obj)
    if status is None:
        o["spec"].pop("status", None)
    else:
        o["spec"]["status"] = status
    return o


def gates_run(**spec):
    """What PaC creates from the gitops template (GO-4) for a pull request."""
    s = {"pipelineRef": ref("gate-orchestrator"), "taskRunTemplate": {"serviceAccountName": "gate-orchestrator"},
         "params": [{"name": "repo-url", "value": REPO}, {"name": "revision", "value": SHA}, {"name": "pr-number", "value": "17"},
                    {"name": "parallelism", "value": "3"}]}
    s.update(spec)
    return {"apiVersion": "tekton.dev/v1", "kind": "PipelineRun",
            "metadata": {"generateName": "gates-",
                         "annotations": {"pipelinesascode.tekton.dev/repo-url": REPO, "pipelinesascode.tekton.dev/sha": SHA,
                                         "pipelinesascode.tekton.dev/event-type": "pull_request", "pipelinesascode.tekton.dev/branch": "main",
                                         "pipelinesascode.tekton.dev/source-branch": "feature-x"},
                         "labels": {"pipelinesascode.tekton.dev/pull-request": "17", "pipelinesascode.tekton.dev/url-org": "o",
                                    "pipelinesascode.tekton.dev/url-repository": "gitops-sample"}}, "spec": s}


class GateChildren(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        docs = helm(CHART, "-f", VALUES)
        cls.pols = {d["metadata"]["name"]: d["spec"] for d in docs if d["kind"] == "ValidatingAdmissionPolicy"}
        cls.binds = {d["metadata"]["name"]: d["spec"] for d in docs if d["kind"] == "ValidatingAdmissionPolicyBinding"}
        cls.kids = cls.pols["cicd-gate-children"]
        cls.acct = cls.pols["cicd-gate-orchestrator-account"]
        cls.work = cls.pols["cicd-gate-orchestrator-workloads"]
        cls.shape = cls.pols["cicd-run-shape"]

    def ok(self, pol, obj, user, **kw):
        r = evaluate(pol, obj, user, **kw)
        self.assertEqual(r, [], r)

    def no(self, pol, obj, user, msg=None, **kw):
        r = evaluate(pol, obj, user, **kw)
        self.assertTrue(r, "admitted, expected a refusal")
        if msg:
            self.assertTrue(any(msg in m for m in r), (msg, r))

    # ---- deny from the start, v1 only ----
    def test_bindings_deny_from_the_start(self):
        for n in ("cicd-gate-children", "cicd-gate-orchestrator-account", "cicd-gate-orchestrator-workloads"):
            self.assertEqual(self.binds[n]["validationActions"], ["Deny"], n)
            self.assertEqual(self.binds[n]["policyName"], n)
            self.assertEqual(self.pols[n]["failurePolicy"], "Fail")
            for r in self.pols[n]["matchConstraints"]["resourceRules"]:
                self.assertEqual(r["apiVersions"], ["v1"], n)

    # ---- children: created ----
    def test_a_pending_child_of_a_gates_run_is_admitted_for_every_gate_pipeline(self):
        pipelines = self.kids["variables"][[v["name"] for v in self.kids["variables"]].index("catalog")]["expression"]
        names = list(yaml.safe_load(pipelines))
        self.assertGreater(len(names), 8)
        for n in names:
            gate = n[: -len("-check")]
            params = [{"name": "repo-url", "value": REPO}, {"name": "revision", "value": SHA}, {"name": "pr-number", "value": "17"}]
            if n in ("clearance-gate-check", "policy-validation-check", "values-check", "provenance-check"):
                params.append({"name": "app-name", "value": "sample"})
            if n == "provenance-check":
                params.append({"name": "app-namespace", "value": NS})
            specs = [{"pipelineTaskName": "render", "serviceAccountName": "source-runner"}] if n in self.RENDERS else None
            self.ok(self.kids, child(gate, params=params, taskRunSpecs=specs), ORCH)

    RENDERS = ("policy-validation-check", "clearance-gate-check", "values-check")

    def test_a_child_that_runs_the_repositorys_code_must_run_it_as_source_runner(self):
        fetch = {"pipelineTaskName": "fetch", "serviceAccountName": "clearance-gate"}
        for n in self.RENDERS:
            gate = n[: -len("-check")]
            self.no(self.kids, child(gate), ORCH, "left out, that code would run as pipeline-runner")
            self.no(self.kids, child(gate, taskRunSpecs=[]), ORCH, "left out, that code would run as pipeline-runner")
        self.no(self.kids, child("clearance-gate", taskRunSpecs=[fetch]), ORCH, "left out, that code would run as pipeline-runner")
        self.no(self.kids, child("clearance-gate", taskRunSpecs=[{"pipelineTaskName": "render", "serviceAccountName": "clearance-gate"}]), ORCH, "only where")
        self.ok(self.kids, child("image-scan"), ORCH)
        # starting or cancelling one is an update of spec.status: the rule is about the create
        self.ok(self.kids, with_status(child("values"), None), ORCH, old=child("values"), operation="UPDATE")

    def test_the_clearance_gate_child_with_its_accounts_and_workspace_is_admitted(self):
        c = child("clearance-gate", params=[{"name": "repo-url", "value": REPO}, {"name": "revision", "value": SHA},
                                            {"name": "app-name", "value": "sample"}, {"name": "pr-number", "value": "17"}],
                  workspaces=[{"name": "gate", "volumeClaimTemplate": copy.deepcopy(VCT)}],
                  taskRunSpecs=[{"pipelineTaskName": "render", "serviceAccountName": "source-runner"},
                                {"pipelineTaskName": "fetch", "serviceAccountName": "clearance-gate"},
                                {"pipelineTaskName": "register", "serviceAccountName": "clearance-gate"},
                                {"pipelineTaskName": "join-release", "serviceAccountName": "release-record-writer"}],
                  timeouts={"tasks": "30m", "finally": "4m", "pipeline": "34m"})
        self.ok(self.kids, c, ORCH)

    def test_refused_creates(self):
        k = self.kids
        self.no(k, child(pipelineRef=ref("release")), ORCH, "cluster resolver")
        self.no(k, child(pipelineRef=ref("gate-orchestrator")), ORCH, "cluster resolver")
        r = ref("sast-check"); r["params"][2]["value"] = "somewhere-else"
        self.no(k, child(pipelineRef=r), ORCH, "catalog namespace")
        r = ref("sast-check"); r["resolver"] = "git"
        self.no(k, child(pipelineRef=r), ORCH, "cluster resolver")
        self.no(k, child(pipelineRef=None, pipelineSpec={"tasks": []}), ORCH, "pipelineSpec")
        c = child(); c["metadata"].pop("ownerReferences")
        self.no(k, c, ORCH, "ownerReference")
        c = child(); c["metadata"]["ownerReferences"][0]["controller"] = False
        self.no(k, c, ORCH, "ownerReference")
        c = child(); c["metadata"]["ownerReferences"] = [owner("sast-xyz")]
        self.no(k, c, ORCH, "ownerReference")
        c = child(); c["metadata"]["ownerReferences"] = [owner("gates-a", kind="ConfigMap")]
        self.no(k, c, ORCH, "ownerReference")
        c = child(); c["metadata"]["ownerReferences"] = [owner("gates-a"), owner("gates-b")]
        self.no(k, c, ORCH, "ownerReference")
        c = child(); c["metadata"]["ownerReferences"] = [owner(blockOwnerDeletion=True)]
        self.no(k, c, ORCH, "ownerReference")
        self.no(k, child(taskRunTemplate={"serviceAccountName": "gate-orchestrator"}), ORCH, "pipeline-runner")
        self.no(k, child(taskRunTemplate={"serviceAccountName": "release-record-writer"}), ORCH, "pipeline-runner")
        self.no(k, child(taskRunTemplate={"serviceAccountName": "pipeline-runner", "podTemplate": {"volumes": []}}), ORCH, "hostAliases")
        self.no(k, child(taskRunSpecs=[{"pipelineTaskName": "x", "serviceAccountName": "gate-orchestrator"}]), ORCH, "Never as gate-orchestrator")
        self.no(k, child(taskRunSpecs=[{"pipelineTaskName": "x", "serviceAccountName": "clearance-gate"}]), ORCH, "only where")
        self.no(k, child("sast", taskRunSpecs=[{"pipelineTaskName": "fetch", "serviceAccountName": "clearance-gate"}]), ORCH, "only where")
        self.no(k, child(taskRunSpecs=[{"pipelineTaskName": "x", "serviceAccountName": "pipeline-runner", "podTemplate": {}}]), ORCH, "taskRunSpecs")
        self.no(k, child(params=[{"name": "image-repo", "value": "ghcr.io/o/x"}]), ORCH, "parameters")
        self.no(k, child(params=[{"name": "repo-url", "value": "not a url"}]), ORCH, "parameters")
        self.no(k, child(params=[{"name": "repo-url", "value": REPO}, {"name": "repo-url", "value": REPO}]), ORCH, "once each")
        self.no(k, child("provenance", params=[{"name": "app-name", "value": "other"}]), ORCH, "own")
        self.no(k, child("provenance", params=[{"name": "app-namespace", "value": "app-other-cicd"}]), ORCH, "own")
        self.no(k, child(workspaces=[{"name": "gate", "volumeClaimTemplate": {"spec": {"accessModes": ["ReadWriteOnce"], "dataSource": {"name": "x"},
                                                                                  "resources": {"requests": {"storage": "1Gi"}}}}}]), ORCH, "workspaces")
        self.no(k, child(workspaces=[{"name": "gate", "secret": {"secretName": "app-secrets"}}]), ORCH, "workspaces")

    def test_a_child_is_created_pending_never_started(self):
        for st in (None, "", "Cancelled", "PipelineRunPending-ish"):
            self.no(self.kids, with_status(child(), st), ORCH, "Pending")

    def test_a_child_wears_no_pac_or_glidepath_marks(self):
        for md in ({"labels": {"pipelinesascode.tekton.dev/pull-request": "17"}},
                   {"annotations": {"pipelinesascode.tekton.dev/sha": SHA}},
                   {"annotations": {"glidepath.io/origin-ref": "refs/heads/main"}}):
            c = child(); c["metadata"].update(md)
            self.no(self.kids, c, ORCH, "carries no glidepath.io")
        c = child(); c["metadata"]["labels"]["hangar.io/anything"] = "ok"
        self.ok(self.kids, c, ORCH)

    def test_only_gate_orchestrator_in_its_own_cicd_namespace_is_this_policys_concern(self):
        hostile = child(pipelineRef=ref("release"))
        for user in (PAC, TEKTON, TRIGGER, "kubernetes-admin", "system:serviceaccount:app-other-cicd:gate-orchestrator",
                     "system:serviceaccount:platform-system:gate-orchestrator"):
            self.assertIsNone(evaluate(self.kids, hostile, user), user)
        for ns in ("platform-catalog", "app-sample-prod", "app-sample-cicd-extra", ""):
            self.assertIsNone(evaluate(self.kids, hostile, "system:serviceaccount:%s:gate-orchestrator" % ns, namespace=ns), ns)

    # ---- children: updated ----
    def upd(self, old, new, **kw):
        return evaluate(self.kids, new, ORCH, old=old, operation="UPDATE", **kw)

    def test_starting_a_pending_child_is_admitted(self):
        old = child()
        self.assertEqual(self.upd(old, with_status(old, None)), [])
        self.assertEqual(self.upd(old, with_status(old, "")), [])

    def test_cancelling_a_child_is_admitted(self):
        old = child()
        for st in ("Cancelled", "CancelledRunFinally", "StoppedRunFinally"):
            self.assertEqual(self.upd(old, with_status(old, st)), [], st)       # while still pending
            self.assertEqual(self.upd(with_status(old, None), with_status(old, st)), [], st)   # while running

    def test_an_update_to_a_run_that_is_not_a_gate_child_is_refused(self):
        for md_owner in (None, [owner("sast-xyz")], [owner("gates-a", controller=False)], [owner("gates-a", kind="TaskRun")]):
            old = child()
            old["metadata"].pop("ownerReferences")
            if md_owner:
                old["metadata"]["ownerReferences"] = md_owner
            new = with_status(old, "Cancelled")
            r = self.upd(old, new)
            self.assertTrue(r and any("gate child run" in m for m in r), (md_owner, r))
        # the gates- run itself: PaC's, no PipelineRun owner
        pac = gates_run()
        r = self.upd(pac, with_status(pac, "Cancelled"))
        self.assertTrue(r and any("gate child run" in m for m in r), r)

    def test_an_update_of_anything_but_spec_status_is_refused(self):
        old = child()
        def changed(f):
            n = copy.deepcopy(old); f(n); return self.upd(old, n)
        for label, f in (
            ("a label", lambda n: n["metadata"]["labels"].update({"x": "y"})),
            ("a PaC label", lambda n: n["metadata"]["labels"].update({"pipelinesascode.tekton.dev/pull-request": "9"})),
            ("an annotation", lambda n: n["metadata"].update({"annotations": {"glidepath.io/origin-ref": "x"}})),
            ("the owner", lambda n: n["metadata"].update({"ownerReferences": [owner("gates-zzzzz")]})),
            ("the owner dropped", lambda n: n["metadata"].pop("ownerReferences")),
            ("a finalizer", lambda n: n["metadata"].update({"finalizers": ["x"]})),
            ("a param", lambda n: n["spec"]["params"].append({"name": "x", "value": "y"})),
            ("the pipeline", lambda n: n["spec"].update({"pipelineRef": ref("release")})),
            ("the account", lambda n: n["spec"]["taskRunTemplate"].update({"serviceAccountName": "gate-orchestrator"})),
            ("a field added", lambda n: n["spec"].update({"timeouts": {"pipeline": "1h"}})),
        ):
            n = copy.deepcopy(old); f(n); n["spec"]["status"] = "Cancelled"
            r = self.upd(old, n)
            self.assertTrue(r and any("only spec.status" in m for m in r), (label, r))
        # and without a status change at all
        n = copy.deepcopy(old); n["metadata"]["labels"]["x"] = "y"
        self.assertTrue(self.upd(old, n))

    def test_a_status_never_goes_back_to_pending_or_to_another_value(self):
        started = with_status(child(), None)
        self.assertTrue(self.upd(started, with_status(started, "PipelineRunPending")))
        self.assertTrue(self.upd(child(), with_status(child(), "Garbage")))

    # ---- the account ----
    def test_the_gates_run_pac_starts_is_admitted(self):
        self.ok(self.acct, gates_run(), PAC)
        self.ok(self.shape, gates_run(), PAC)

    def test_the_delivered_gitops_template_is_admitted_as_it_stands(self):
        """GO-4: the real file the resync delivers (pull-request-gates.yaml), with what PaC fills in, passes every policy that judges a gates- run."""
        path = os.path.join(ROOT, "charts", "glidepath-app", "files", "onboarding-templates", "gitops-repo-orchestrated", "pull-request-gates.yaml")
        text = open(path).read()
        for k, v in {"{{ repo_url }}": REPO, "{{ revision }}": SHA, "{{ pull_request_number }}": "17", "<APP_NAME>": "sample", "<GATES_PARALLELISM>": "3"}.items():
            text = text.replace(k, v)
        run = yaml.safe_load(text)
        self.assertEqual(run["metadata"]["generateName"], "gates-")
        self.assertEqual(run["spec"]["taskRunTemplate"]["serviceAccountName"], "gate-orchestrator")
        self.assertEqual(run["metadata"]["annotations"]["pipelinesascode.tekton.dev/cancel-in-progress"], "true")
        # PaC adds its own annotations and labels at creation; the file's own go with them
        ref = gates_run()
        run["metadata"]["annotations"].update(ref["metadata"]["annotations"])
        run["metadata"]["labels"].update(ref["metadata"]["labels"])
        self.assertEqual(run["spec"]["params"], ref["spec"]["params"])
        for pol in (self.acct, self.shape):
            self.ok(pol, run, PAC)
        # not by anyone else, and not with a changed account or Pipeline
        self.no(self.acct, run, TRIGGER, "Pipelines-as-Code controller")

    def test_gate_orchestrator_belongs_to_the_gate_orchestrator_pipeline_started_by_pac(self):
        a = self.acct
        for name in ("sast-check", "build", "release", "promote"):
            self.no(a, gates_run(pipelineRef=ref(name)), PAC, "gate-orchestrator Pipeline")
        r = ref("gate-orchestrator"); r["params"][2]["value"] = "elsewhere"
        self.no(a, gates_run(pipelineRef=r), PAC, "catalog namespace")
        r = ref("gate-orchestrator"); r["resolver"] = "git"
        self.no(a, gates_run(pipelineRef=r), PAC, "cluster resolver")
        self.no(a, gates_run(pipelineRef=None, pipelineSpec={"tasks": []}), PAC, "gate-orchestrator Pipeline")
        # any per-task override of another run
        o = gates_run(pipelineRef=ref("sast-check"), taskRunTemplate={"serviceAccountName": "pipeline-runner"},
                      taskRunSpecs=[{"pipelineTaskName": "x", "serviceAccountName": "gate-orchestrator"}])
        self.no(a, o, PAC, "gate-orchestrator Pipeline")
        o = gates_run(taskRunSpecs=[{"pipelineTaskName": "x", "serviceAccountName": "gate-orchestrator"}])
        self.no(a, o, PAC, "overrides")
        # any other creator: pipeline-trigger (what the cdevents broker impersonates), a person, the account itself
        for user in (TRIGGER, ORCH, "kubernetes-admin", "system:serviceaccount:tekton-pipelines:pipelines-as-code-watcher", "system:serviceaccount:platform-system:glidepath-api"):
            self.no(a, gates_run(), user, "Pipelines-as-Code controller")
        # an update is judged on the shape alone (the creator is not known to it)
        self.assertEqual(evaluate(a, gates_run(), TEKTON, operation="UPDATE"), [])
        self.no(a, gates_run(pipelineRef=ref("build")), TEKTON, operation="UPDATE")

    def test_the_gates_run_is_a_pr_run_so_cicd_run_shape_holds_its_params(self):
        self.no(self.shape, gates_run(taskRunTemplate={"serviceAccountName": "pipeline-runner"}), PAC, "pipeline-runner")
        self.no(self.shape, gates_run(taskRunTemplate={"serviceAccountName": "default"}), PAC)
        self.no(self.shape, gates_run(taskRunSpecs=[{"pipelineTaskName": "run-gates", "serviceAccountName": "release-record-writer"}]), PAC, "may run as")
        self.no(self.shape, gates_run(params=[{"name": "repo-url", "value": REPO}, {"name": "revision", "value": SHA}, {"name": "pr-number", "value": "17"},
                                              {"name": "parallelism", "value": "99999"}]), PAC, "parameters")
        self.no(self.shape, gates_run(params=[{"name": "repo-url", "value": REPO}, {"name": "image-repo", "value": "x"}]), PAC)
        # every other Pipeline still runs as pipeline-runner only
        sast = gates_run(pipelineRef=ref("sast-check"), params=[{"name": "repo-url", "value": REPO}, {"name": "revision", "value": SHA}])
        self.no(self.shape, sast, PAC, "pipeline-runner")
        sast["spec"]["taskRunTemplate"] = {"serviceAccountName": "pipeline-runner"}
        self.ok(self.shape, sast, PAC)

    # ---- TaskRuns and pods ----
    def test_taskruns_and_pods_that_name_the_account_are_the_tekton_controllers(self):
        tr = {"apiVersion": "tekton.dev/v1", "kind": "TaskRun", "metadata": {"name": "t"}, "spec": {"serviceAccountName": "gate-orchestrator"}}
        tr2 = {"apiVersion": "tekton.dev/v1", "kind": "TaskRun", "metadata": {"name": "t"}, "spec": {"taskRunTemplate": {"serviceAccountName": "gate-orchestrator"}}}
        pod = {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "p"}, "spec": {"serviceAccountName": "gate-orchestrator", "containers": []}}
        pod2 = {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "p"}, "spec": {"serviceAccount": "gate-orchestrator", "containers": []}}
        for o in (tr, tr2, pod, pod2):
            self.ok(self.work, o, TEKTON)
            for user in (ORCH, TRIGGER, PAC, "kubernetes-admin", "system:serviceaccount:app-sample-cicd:pipeline-runner"):
                self.no(self.work, o, user, "Tekton controller")
        for o in ({"spec": {"serviceAccountName": "pipeline-runner"}}, {"spec": {}}, {"spec": {"serviceAccountName": "source-runner"}}):
            for user in (TRIGGER, "kubernetes-admin"):
                self.assertIsNone(evaluate(self.work, o, user), (o, user))
        self.assertIsNone(evaluate(self.work, pod, TRIGGER, namespace="platform-system"))

    # ---- no expression raises on a sparse object ----
    def test_sparse_objects_do_not_raise(self):
        specs = ({}, {"pipelineRef": {}}, {"pipelineRef": {"params": [{}]}}, {"pipelineRef": {"params": [{"name": "name"}]}},
                 {"pipelineRef": {"params": [{"name": "name", "value": 3}]}}, {"taskRunSpecs": [{}]}, {"params": [{}]},
                 {"params": [{"name": "repo-url"}]}, {"params": [{"name": "repo-url", "value": ["a"]}]}, {"workspaces": [{}]},
                 {"taskRunTemplate": {}}, {"taskRunTemplate": {"podTemplate": {}}, "status": 3}, {"taskRunSpecs": [{"serviceAccountName": "gate-orchestrator"}]},
                 {"taskRunTemplate": {"serviceAccountName": "gate-orchestrator"}})
        mds = ({}, {"annotations": {}, "labels": {}}, {"ownerReferences": [{}]}, {"ownerReferences": [{"name": 3}]}, {"ownerReferences": []})
        for spec in specs:
            for md in mds:
                obj = {"apiVersion": "tekton.dev/v1", "kind": "PipelineRun", "metadata": md, "spec": spec}
                for op in ("CREATE", "UPDATE"):
                    for pol, user in ((self.kids, ORCH), (self.acct, PAC), (self.work, TEKTON)):
                        r = evaluate(pol, copy.deepcopy(obj), user, old=copy.deepcopy(obj), operation=op)
                        self.assertTrue(r is None or isinstance(r, list))
        for obj in ({"spec": {}}, {}):
            for pol, user in ((self.kids, ORCH), (self.acct, PAC), (self.work, TEKTON)):
                try:
                    evaluate(pol, copy.deepcopy(obj), user, old=copy.deepcopy(obj), operation="UPDATE")
                except celpy.CELEvalError:
                    # a request with no spec at all is never made for these resources; the matchConditions guard has() on it
                    self.fail("raised on %r" % obj)

    # ---- the lists agree with the catalog ----
    def test_the_child_pipelines_and_their_params_are_the_catalogs(self):
        cat = {d["metadata"]["name"]: d for d in helm(CATALOG, "-f", os.path.join(CATALOG, "tests", "values.example.yaml"), "--namespace", "platform-catalog")
               if d["kind"] == "Pipeline"}
        values = yaml.safe_load(open(os.path.join(CHART, "values.yaml")))["cicdRunAdmission"]
        self.assertGreater(len(values["gateChildrenPipelines"]), 8)
        for n in values["gateChildrenPipelines"]:
            self.assertIn(n, cat, n)
            self.assertEqual(set(values["pipelines"][n]["params"]) - {p["name"] for p in cat[n]["spec"]["params"]}, set(), n)
        self.assertEqual(values["pipelineAccounts"], {"gate-orchestrator": "gate-orchestrator"})
        self.assertEqual(set(values["pipelines"]["gate-orchestrator"]["params"]), {p["name"] for p in cat["gate-orchestrator"]["spec"]["params"]})


if __name__ == "__main__":
    unittest.main()
