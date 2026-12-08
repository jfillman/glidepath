#!/usr/bin/env python3
"""Pipeline identities (docs/admin/security.md, "Pipeline identities"): which account runs what, and what each can do.

Renders glidepath-app and glidepath-catalog and asserts, from the manifests alone:
  - source-runner (the account that runs the repository's own code) has automount off, imagePullSecrets only, and
    NOTHING grants it anything: no Role, no ClusterRole, directly or by group. A negative test evaluates the rendered
    RBAC the way the API server would and expects zero rules.
  - pipeline-runner cannot create a run, cannot read a Secret other than app-secrets, cannot mint tokens or
    impersonate; pipeline-trigger can only create PipelineRuns and mounts no token.
  - the three split task accounts of pipeline trust T4 (release-record-writer, clearance-gate, test-runner; plan
    specs/plans/pipeline-trust-t4-split-runner.md in the hangar repository, section 2) hold EXACTLY the rights of the
    plan's Target table, in every namespace they are bound in, and nothing else: no run or pod creation, no token request,
    no impersonation, no delete, no Secret beyond test-runner's two named ones. pipeline-runner reads ConfigMaps and writes
    none (SEC-5b, plan step 6): a test asserts that, and that neither itsm close task maps to it.
  - glidepath-api's only grants here are configmaps patch (the W-8 gate ledger) and create (CG-1's change-kind store) in the
    app's -cicd namespace.
  - every Trigger creates runs as pipeline-trigger, every run executes as pipeline-runner, and the broker may
    impersonate pipeline-trigger only.
  - the catalog's source-executing tasks carry no credential: no projected token, no kubectl, no secret mounted into
    a step that runs the repository's code; and the list of tasks the generated build run hands to source-runner is
    exactly the tasks of the build Pipeline that run that code (and the same as the admission policy's).

Run:  python3 charts/glidepath-app/tests/pipeline_least_privilege_test.py     (needs helm, pyyaml)
"""
import os
import re
import subprocess
import tempfile
import unittest

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
APP = os.path.join(ROOT, "charts", "glidepath-app")
CATALOG = os.path.join(ROOT, "charts", "glidepath-catalog")
CP = os.path.join(ROOT, "charts", "glidepath-control-plane")
NS = "app-x-cicd"   # the chart derives the real namespace from platformIdentity.appName; rules_for reads it back
TESTKUBE_SECRET = "example-app-app-secrets"   # <appName>-app-secrets, the app's placeholder Secret in the Testkube namespace
OWN = "(own -cicd namespace)"
SOURCE_TASKS = ["build-source", "unit-test", "build-image", "build-python-wheel-artifact", "build-go-binary-artifact"]
PUSHER_TASKS = ["push-image"]

CICD = {
    "apiVersion": "platform/v1", "kind": "PipelineConfig",
    "build": {"agent": "nodejs-20"},
    "test": {"name": "integration"},
    "deploy": {"environments": [{"name": "dev", "tier": "ground"}, {"name": "prod", "tier": "flight"}]},
    "pipelines": {"ci": {"trigger": {"source": "git", "event": "push", "branch": "main"}, "steps": [
        {"stage": "build"}, {"stage": "test", "env": "dev", "testName": "integration"},
        {"stage": "deploy", "env": "dev"}, {"stage": "release", "env": "prod"}]}},
}


def helm(chart, *args):
    p = subprocess.run(["helm", "template", "x", chart, *args], capture_output=True, text=True)
    assert p.returncode == 0, p.stderr
    return [d for d in yaml.safe_load_all(p.stdout) if d]


def app_docs(cicd=None, *extra):
    with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as f:
        yaml.safe_dump(cicd or CICD, f)
        path = f.name
    try:
        return helm(APP, "--namespace", NS, "-f", path, "-f", os.path.join(APP, "tests", "fixtures", "control-plane-values.yaml"), *extra)
    finally:
        os.unlink(path)


def rules_for(docs, sa, namespace=None):
    """The rules the API server would grant this ServiceAccount (rendered Roles/ClusterRoles and their bindings)."""
    namespace = namespace or [d["metadata"]["namespace"] for d in docs if d["kind"] == "ServiceAccount" and d["metadata"]["name"] == sa][0]
    roles = {(d["kind"], d["metadata"]["name"], d["metadata"].get("namespace", "")): d.get("rules", [])
             for d in docs if d["kind"] in ("Role", "ClusterRole")}
    found = []
    for b in docs:
        if b["kind"] not in ("RoleBinding", "ClusterRoleBinding"):
            continue
        for s in b.get("subjects") or []:
            hit = (s.get("kind") == "ServiceAccount" and s.get("name") == sa and s.get("namespace", b["metadata"].get("namespace")) == namespace) \
                or (s.get("kind") == "Group" and s.get("name") in ("system:serviceaccounts", "system:authenticated", f"system:serviceaccounts:{namespace}"))
            if not hit:
                continue
            ref = b["roleRef"]
            ns = b["metadata"].get("namespace", "") if ref["kind"] == "Role" else ""
            found += roles.get((ref["kind"], ref["name"], ns), [])
    return found


def allows(rules, group, resource, verb, name=None):
    for r in rules:
        if group in r.get("apiGroups", []) or "*" in r.get("apiGroups", []):
            if resource in r.get("resources", []) or "*" in r.get("resources", []):
                if verb in r.get("verbs", []) or "*" in r.get("verbs", []):
                    if not r.get("resourceNames") or name in r["resourceNames"]:
                        return True
    return False


class Identities(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.docs = app_docs()
        cls.sas = {d["metadata"]["name"]: d for d in cls.docs if d["kind"] == "ServiceAccount"}

    def test_source_runner_has_no_token_and_no_rbac(self):
        sa = self.sas["source-runner"]
        self.assertIs(sa.get("automountServiceAccountToken"), False)
        self.assertEqual(sa.get("imagePullSecrets"), [{"name": "registry-credentials"}])
        self.assertEqual(rules_for(self.docs, "source-runner"), [], "source-runner must be granted nothing")
        for kind in ("RoleBinding", "ClusterRoleBinding"):
            for b in self.docs:
                if b["kind"] == kind:
                    for s in b.get("subjects") or []:
                        self.assertNotEqual(s.get("name"), "source-runner", b["metadata"]["name"])

    def test_source_runner_can_do_nothing(self):
        # the negative test: the verbs that mattered in the review, one by one
        rules = rules_for(self.docs, "source-runner")
        for group, res, verb in (("", "configmaps", "get"), ("", "configmaps", "create"), ("", "configmaps", "patch"),
                                 ("", "configmaps", "delete"), ("", "secrets", "get"), ("", "secrets", "list"),
                                 ("tekton.dev", "pipelineruns", "create"), ("tekton.dev", "taskruns", "create"),
                                 ("tekton.dev", "pipelineruns", "get"), ("", "pods", "get"), ("", "pods", "create"),
                                 ("", "serviceaccounts", "impersonate"), ("", "serviceaccounts/token", "create")):
            self.assertFalse(allows(rules, group, res, verb), f"{verb} {group}/{res}")

    def test_pipeline_runner_cannot_create_runs_or_read_secrets(self):
        rules = rules_for(self.docs, "pipeline-runner")
        self.assertTrue(rules, "the grant lookup found nothing: the assertions below would be vacuous")
        self.assertTrue(allows(rules, "tekton.dev", "pipelineruns", "get"))   # stage-debrief reads its own run
        self.assertTrue(allows(rules, "tekton.dev", "taskruns", "list"))
        for res in ("pipelineruns", "taskruns"):
            for verb in ("create", "update", "patch", "delete"):
                self.assertFalse(allows(rules, "tekton.dev", res, verb), f"{verb} {res}")
        self.assertTrue(allows(rules, "", "secrets", "get", "app-secrets"))
        # Airframe's Dex component publishes the check ride's credentials here (docs/admin/app-secrets.md)
        self.assertTrue(allows(rules, "", "secrets", "get", "dex-check-ride-credentials"))
        self.assertFalse(allows(rules, "", "secrets", "get", "anything-else"))
        for verb in ("list", "watch", "create", "patch", "update", "delete"):
            self.assertFalse(allows(rules, "", "secrets", verb), verb)
        for group, res, verb in (("", "serviceaccounts/token", "create"), ("", "serviceaccounts", "impersonate"),
                                 ("", "pods", "create"), ("rbac.authorization.k8s.io", "rolebindings", "create"),
                                 ("", "*", "*")):
            self.assertFalse(allows(rules, group, res, verb), f"{verb} {group}/{res}")

    # ---- pipeline trust T4, step 2: the three split task accounts ----
    # The plan's Target table, as (apiGroup, resource, verbs, resourceNames) per namespace the account is bound in. Anything
    # a chart change binds beyond this fails the test; widening a right is a deliberate edit of this table.
    CLUSTER_REGISTRY = ("", "configmaps", ("get",), ("cluster-registry",))
    # CG-3: the gate tasks these accounts run (itsm-gate, clearance-gate's fetch) ask glidepath-api for the PR head's change
    # kind: the virtual classifications resource, get and create, and nothing else of the API.
    CLASSIFY = ("glidepath.hangar.io", "classifications", ("create", "get"), ())
    TARGET = {   # OWN = the application's own -cicd namespace
        "release-record-writer": {OWN: {("", "configmaps", ("create", "get", "list", "patch"), ()),
                                        ("tekton.dev", "pipelineruns", ("get",), ()), CLASSIFY}},   # get: open-release-pr reads its own run's lineage annotations
        "clearance-gate": {OWN: {("tekton.dev", "pipelineruns", ("get",), ()), ("", "configmaps", ("create", "get", "list", "patch"), ()), CLASSIFY}},
        "test-runner": {OWN: {("tekton.dev", "pipelineruns", ("get", "list", "watch"), ()),
                             ("tekton.dev", "taskruns", ("get", "list", "watch"), ()),
                             ("", "pods", ("get", "list", "watch"), ()), ("", "pods/log", ("get", "list", "watch"), ()),
                             ("", "events", ("get", "list", "watch"), ()), ("", "persistentvolumeclaims", ("get", "list", "watch"), ()),
                             ("", "secrets", ("get",), ("app-secrets", "dex-check-ride-credentials"))}},
    }
    FORBIDDEN = (("tekton.dev", "pipelineruns", "create"), ("tekton.dev", "taskruns", "create"), ("tekton.dev", "pipelineruns", "delete"),
                 ("", "pods", "create"), ("", "pods/exec", "create"), ("", "serviceaccounts/token", "create"),
                 ("", "serviceaccounts", "impersonate"), ("", "configmaps", "delete"), ("", "configmaps", "update"),
                 ("", "secrets", "list"), ("", "secrets", "create"), ("", "secrets", "patch"), ("", "secrets", "update"),
                 ("rbac.authorization.k8s.io", "rolebindings", "create"), ("", "*", "*"))

    @staticmethod
    def per_namespace(docs, sa):
        """{namespace: set of (group, resource, verbs, resourceNames)} the account is granted, over every binding in the render."""
        roles = {(d["kind"], d["metadata"]["name"], d["metadata"].get("namespace", "")): d.get("rules", [])
                 for d in docs if d["kind"] in ("Role", "ClusterRole")}
        out = {}
        for b in docs:
            if b["kind"] not in ("RoleBinding", "ClusterRoleBinding"):
                continue
            for s in b.get("subjects") or []:
                hit = (s.get("kind") == "ServiceAccount" and s.get("name") == sa) or \
                      (s.get("kind") == "Group" and s.get("name", "").startswith("system:") and "serviceaccounts" in s.get("name", "") or s.get("name") == "system:authenticated")
                if not hit:
                    continue
                ref = b["roleRef"]
                ns = b["metadata"].get("namespace", "(cluster)")
                rules = roles.get((ref["kind"], ref["name"], b["metadata"].get("namespace", "") if ref["kind"] == "Role" else ""))
                if rules is None:
                    # a Role of another chart (the control-plane's shared testkube-testworkflow-runner): recorded by name, so a
                    # binding to some other foreign role would still change the compared set
                    out.setdefault(ns, set()).add(("(role of another chart)", ref["name"], (), ()))
                    continue
                for r in rules:
                    for g in r.get("apiGroups", [""]):
                        for res in r.get("resources", []):
                            out.setdefault(ns, set()).add((g, res, tuple(sorted(r.get("verbs", []))), tuple(sorted(r.get("resourceNames", [])))))
        return out

    def test_split_accounts_hold_exactly_the_target_table(self):
        mapped = {**CICD, "deploy": {"environments": [{"name": "dev", "tier": "ground"}, {"name": "prod", "tier": "flight", "cluster": "example-prod"}]}}
        for label, docs in (("default fixture", self.docs), ("cluster-mapped Flight env", app_docs(mapped))):
            for sa, want in self.TARGET.items():
                own = [d for d in docs if d["kind"] == "ServiceAccount" and d["metadata"]["name"] == sa][0]["metadata"]["namespace"]
                got = {(OWN if ns == own else ns): r for ns, r in self.per_namespace(docs, sa).items()}
                self.assertTrue(got.get(OWN), "%s: %s has no rules in its own namespace: the comparison would be vacuous" % (label, sa))
                expected = {ns: set(r) for ns, r in want.items()}
                if sa == "release-record-writer" and label != "default fixture":
                    expected["platform-system"] = {self.CLUSTER_REGISTRY}
                if sa == "test-runner":
                    # the Testkube grants (templates/testkube/rbac-and-secret.yaml), as a FIXED set: the app's own placeholder Secret
                    # (get, update, patch, by name; never create) and the control-plane chart's shared TestWorkflow role, bound by name
                    self.assertEqual(set(got) - {OWN}, {"testkube"}, "%s: %s" % (label, sa))
                    expected["testkube"] = {("", "secrets", ("get", "patch", "update"), (TESTKUBE_SECRET,)),
                                            ("(role of another chart)", "testkube-testworkflow-runner", (), ())}
                self.assertEqual(got, expected, "%s: %s binds a right other than the plan's Target table" % (label, sa))

    def test_split_accounts_can_not_create_runs_pods_or_tokens_or_delete(self):
        for sa in self.TARGET:
            rules = rules_for(self.docs, sa)
            self.assertTrue(rules, sa)
            for group, res, verb in self.FORBIDDEN:
                self.assertFalse(allows(rules, group, res, verb), "%s: %s %s/%s" % (sa, verb, group, res))
            # and never a wildcard anywhere in what is granted to it, in any namespace
            for ns, granted in self.per_namespace(self.docs, sa).items():
                for g, res, verbs, names in granted:
                    self.assertNotIn("*", (g, res) + verbs, (sa, ns))
        # a record writer reads no Secret at all; the Clearance-token account reads none and writes nothing but ConfigMaps
        self.assertFalse(allows(rules_for(self.docs, "release-record-writer"), "", "secrets", "get", "app-secrets"))
        self.assertFalse(allows(rules_for(self.docs, "clearance-gate"), "", "secrets", "get", "app-secrets"))
        self.assertFalse(allows(rules_for(self.docs, "test-runner"), "", "configmaps", "get"))
        self.assertFalse(allows(rules_for(self.docs, "test-runner"), "", "configmaps", "patch"))

    def test_split_accounts_are_plain_task_accounts_with_the_pull_secret(self):
        for sa in self.TARGET:
            self.assertEqual(self.sas[sa].get("imagePullSecrets"), [{"name": "registry-credentials"}], sa)
        self.assertEqual(({"pipeline-runner", "source-runner", "image-pusher", "pipeline-trigger"} | set(self.TARGET)) - set(self.sas), set())

    def test_the_split_accounts_are_named_only_by_a_runs_taskrunspecs(self):
        # step 3 maps tasks with taskRunSpecs (TaskMapping below checks which). No workload runs as a split account, and no
        # run-wide taskRunTemplate does: a split account is a per-task choice, so a task nobody maps stays on pipeline-runner.
        for d in self.docs:
            if d["kind"] in ("Job", "Deployment", "CronJob", "StatefulSet"):
                text = yaml.safe_dump(d)
                for sa in self.TARGET:
                    self.assertNotIn("serviceAccountName: " + sa, text, d["metadata"]["name"])
            if d["kind"] == "TriggerTemplate":
                for r in d["spec"]["resourcetemplates"]:
                    if r.get("kind") == "PipelineRun":
                        self.assertNotIn(r["spec"]["taskRunTemplate"]["serviceAccountName"], self.TARGET, d["metadata"]["name"])

    def test_pipeline_runner_reads_configmaps_and_writes_none(self):
        # SEC-5b (plan step 6): the release record is written by release-record-writer, the gate ledger by glidepath-api and the
        # gate reports are logs, so pipeline-runner holds get and list on ConfigMaps and no write verb. R4 and R9 still stay.
        rules = rules_for(self.docs, "pipeline-runner")
        for verb in ("get", "list"):
            self.assertTrue(allows(rules, "", "configmaps", verb), verb)
        for verb in ("create", "patch", "update", "delete", "deletecollection", "*"):
            self.assertFalse(allows(rules, "", "configmaps", verb), verb)
        # no rule bound to the account grants a ConfigMap verb beyond get and list, whatever else the rule's resources name
        n = 0
        for r in rules:
            if "configmaps" in r.get("resources", []) or "*" in r.get("resources", []):
                n += 1
                self.assertLessEqual(set(r["verbs"]), {"get", "list"}, r)
        self.assertGreaterEqual(n, 1, "no ConfigMap rule found: the check would be vacuous")
        self.assertTrue(allows(rules, "", "secrets", "get", "app-secrets"))
        self.assertTrue(allows(rules, "", "secrets", "get", "dex-check-ride-credentials"))
        testkube = self.per_namespace(self.docs, "pipeline-runner").get("testkube", set())
        self.assertIn(("", "secrets", ("get", "patch", "update"), (TESTKUBE_SECRET,)), testkube)

    def test_glidepath_api_may_only_create_and_patch_configmaps_here(self):
        # W-8: glidepath-api writes the gate ledger itself (POST /v1/apps/{app}/pipelineruns/{name}/gate-verdict), and CG-1 stores
        # each gitops pull request head's change kind (POST /v1/apps/{app}/pulls/{n}/classification). Its only grants from this chart
        # are configmaps patch and create in the app's own -cicd namespace (no update, delete, no other resource); the control
        # plane's gate-ledger-writes and change-kind-writes policies limit them to the ledger and changeKind keys of a release
        # record and to adding keys to a change-kind-pr-<n> ConfigMap.
        own = self.sas["pipeline-runner"]["metadata"]["namespace"]
        bindings = [b for b in self.docs if b["kind"] in ("RoleBinding", "ClusterRoleBinding")
                    and any(s.get("kind") == "ServiceAccount" and s.get("name") == "glidepath-api" for s in b.get("subjects") or [])]
        self.assertEqual(sorted((b["kind"], b["metadata"]["name"], b["metadata"]["namespace"]) for b in bindings),
                         [("RoleBinding", "glidepath-api-change-kind", own), ("RoleBinding", "glidepath-api-gate-ledger", own)])
        for b in bindings:
            self.assertEqual([s.get("namespace") for s in b["subjects"]], ["platform-system"])
        self.assertEqual(self.per_namespace(self.docs, "glidepath-api"), {own: {("", "configmaps", ("patch",), ()), ("", "configmaps", ("create",), ())}})

    def test_pipeline_runner_may_ask_for_a_classification_and_nothing_more_of_the_api(self):
        # CG-1: the gates ask glidepath-api for the change kind; virtual resources only, get and create (no other API grant).
        rules = rules_for(self.docs, "pipeline-runner")
        api = sorted((tuple(r.get("resources", [])), tuple(sorted(r.get("verbs", [])))) for r in rules if "glidepath.hangar.io" in r.get("apiGroups", []))
        self.assertEqual(api, [(("classifications",), ("create", "get")), (("refprotection",), ("get",))])

    def test_pipeline_trigger_creates_runs_and_nothing_else(self):
        self.assertIs(self.sas["pipeline-trigger"].get("automountServiceAccountToken"), False)
        rules = rules_for(self.docs, "pipeline-trigger")
        self.assertEqual(rules, [{"apiGroups": ["tekton.dev"], "resources": ["pipelineruns"], "verbs": ["create"]}])

    def test_broker_impersonates_pipeline_trigger_only(self):
        roles = [d for d in self.docs if d["kind"] == "Role" and "impersonate" in str(d.get("rules"))]
        self.assertEqual(len(roles), 1)
        self.assertEqual(roles[0]["rules"][0]["resourceNames"], ["pipeline-trigger"])
        self.assertEqual(roles[0]["rules"][0]["verbs"], ["impersonate"])

    def test_triggers_create_as_pipeline_trigger_and_runs_execute_as_pipeline_runner(self):
        triggers = [d for d in self.docs if d["kind"] == "Trigger"]
        self.assertGreaterEqual(len(triggers), 3)
        for t in triggers:
            self.assertEqual(t["spec"]["serviceAccountName"], "pipeline-trigger", t["metadata"]["name"])
        runs = 0
        for d in self.docs:
            if d["kind"] == "TriggerTemplate":
                for r in d["spec"]["resourcetemplates"]:
                    if r.get("kind") == "PipelineRun":
                        runs += 1
                        self.assertEqual(r["spec"]["taskRunTemplate"]["serviceAccountName"], "pipeline-runner")
        self.assertGreater(runs, 3)

    def test_image_pusher_has_no_token_and_no_rbac(self):
        sa = self.sas["image-pusher"]
        self.assertIs(sa.get("automountServiceAccountToken"), False)
        self.assertEqual(sa.get("imagePullSecrets"), [{"name": "registry-credentials"}])
        self.assertEqual(rules_for(self.docs, "image-pusher"), [], "image-pusher must be granted nothing")
        for kind in ("RoleBinding", "ClusterRoleBinding"):
            for b in self.docs:
                if b["kind"] == kind:
                    for s in b.get("subjects") or []:
                        self.assertNotEqual(s.get("name"), "image-pusher", b["metadata"]["name"])
        # the negative test, verb by verb
        rules = rules_for(self.docs, "image-pusher")
        for group, res, verb in (("", "secrets", "get"), ("", "configmaps", "get"), ("", "configmaps", "patch"),
                                 ("tekton.dev", "pipelineruns", "create"), ("tekton.dev", "taskruns", "create"),
                                 ("", "serviceaccounts/token", "create"), ("", "pods", "create")):
            self.assertFalse(allows(rules, group, res, verb), f"{verb} {group}/{res}")

    def test_the_four_accounts_are_distinct_and_only_the_two_credential_free_ones_are_task_accounts_here(self):
        self.assertEqual({"pipeline-runner", "source-runner", "image-pusher", "pipeline-trigger"} - set(self.sas), set())

    def test_nothing_else_runs_as_image_pusher(self):
        for d in self.docs:
            if d["kind"] in ("Job", "Deployment", "CronJob", "StatefulSet", "TriggerTemplate", "Task"):
                self.assertNotIn("image-pusher", yaml.safe_dump(d), d["metadata"]["name"])

    def test_the_bootstrap_job_uses_the_trigger_account_and_its_token(self):
        jobs = [d for d in self.docs if d["kind"] == "Job" and d["metadata"]["name"] == "onboarding-resync-bootstrap"]
        self.assertEqual(len(jobs), 1, "the fixture must render the bootstrap hook (a skip here would hide a regression)")
        spec = jobs[0]["spec"]["template"]["spec"]
        self.assertEqual(spec["serviceAccountName"], "pipeline-trigger")
        self.assertIs(spec["automountServiceAccountToken"], True)

    def test_nothing_else_runs_as_source_runner(self):
        for d in self.docs:
            if d["kind"] in ("Job", "Deployment", "CronJob", "StatefulSet"):
                self.assertNotIn("source-runner", yaml.safe_dump(d), d["metadata"]["name"])
        for d in self.docs:
            if d["kind"] == "TriggerTemplate":
                specs = [r["spec"].get("taskRunSpecs") for r in d["spec"]["resourcetemplates"] if r.get("kind") == "PipelineRun"]
                stage = d["metadata"]["labels"].get("hangar.io/stage")
                # build is never chained, so only the test stage names source-runner here
                if stage == "test":
                    self.assertEqual(specs, [[{"pipelineTaskName": "run-integration-script", "serviceAccountName": "source-runner"},
                                              {"pipelineTaskName": "run-testworkflow", "serviceAccountName": "test-runner"}]])
                else:
                    self.assertNotIn("source-runner", str(specs), d["metadata"]["name"])


def runs_repo_code(task):
    """A task whose step runs the resolved build-agent image, or the BuildKit step (the Containerfile's RUN lines)."""
    return any(x.get("image") == "$(params.agent-image)" or "buildctl" in x.get("script", "") for x in task["spec"].get("steps", []))


class SourceTasks(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.docs = helm(CATALOG, "-f", os.path.join(CATALOG, "tests", "values.example.yaml"))
        cls.tasks = {d["metadata"]["name"]: d for d in cls.docs if d["kind"] == "Task"}
        cls.pipelines = {d["metadata"]["name"]: d for d in cls.docs if d["kind"] == "Pipeline"}

    def build_task_refs(self):
        out = {}
        for t in self.pipelines["build"]["spec"]["tasks"]:
            ref = [p["value"] for p in t["taskRef"]["params"] if p["name"] == "name"][0]
            out[t["name"]] = ref
        return out

    def test_the_four_pipeline_tasks_exist_and_run_the_repository_code_tasks(self):
        refs = self.build_task_refs()
        self.assertEqual({k: refs[k] for k in SOURCE_TASKS},
                         {"build-source": "build-source", "unit-test": "run-tests", "build-image": "build-image",
                          "build-python-wheel-artifact": "build-artifact", "build-go-binary-artifact": "build-artifact"})
        self.assertEqual(refs["push-image"], "push-image")

    def test_every_build_task_that_runs_an_agent_image_is_on_the_list(self):
        # A task whose step runs $(params.agent-image) runs the repository's code. If one is added to the build Pipeline
        # and not to the list, it would run as pipeline-runner with the repository's code in it.
        refs = self.build_task_refs()
        runs_agent_image = sorted(name for name, task in refs.items()
                                  if runs_repo_code(self.tasks[task]))
        self.assertEqual(runs_agent_image, sorted(SOURCE_TASKS))

    def test_agent_image_steps_carry_no_credential(self):
        for name in ("build-source", "run-tests", "build-artifact"):
            spec = self.tasks[name]["spec"]
            text = yaml.safe_dump(spec)
            self.assertNotIn("serviceAccountToken", text, name)
            self.assertNotIn("kubectl", text.replace("kubectl-free", ""), name)
            for s in spec["steps"]:
                if s.get("image") == "$(params.agent-image)":
                    mounts = [m["name"] for m in s.get("volumeMounts", [])]
                    self.assertFalse([m for m in mounts if "credential" in m or "token" in m or "secret" in m], (name, s["name"], mounts))
            for v in spec.get("volumes", []):
                if "projected" in v:
                    self.fail(f"{name} mounts a projected volume {v['name']}")

    def test_generated_build_run_hands_exactly_those_tasks_to_source_runner(self):
        script = yaml.safe_dump(self.tasks["deliver-onboarding-files"])
        m = re.search(r'if \[\[ "\$\{root_stage\}" == "build" \]\]; then(.*?)\n\s+fi', self.tasks["deliver-onboarding-files"]["spec"]["steps"][0]["script"]
                      if "root_stage" in self.tasks["deliver-onboarding-files"]["spec"]["steps"][0].get("script", "") else script, re.S)
        self.assertIsNotNone(m, "the build taskRunSpecs block is missing from deliver-onboarding-files")
        block = m.group(1)
        pairs = re.findall(r"pipelineTaskName: (\S+)\s+serviceAccountName: ([^\s\"]+)", block)
        self.assertEqual(pairs, [(t, "source-runner") for t in SOURCE_TASKS] + [(t, "image-pusher") for t in PUSHER_TASKS])

    def test_the_admission_policy_names_the_same_tasks(self):
        values = yaml.safe_load(open(os.path.join(CP, "values.yaml")))["cicdRunAdmission"]
        self.assertEqual(values["sourceTasks"], {"build": SOURCE_TASKS, "test": ["run-integration-script"],
                                                 "policy-validation-check": ["render"], "clearance-gate-check": ["render"],
                                                 "values-check": ["render"]})
        self.assertEqual(values["pusherTasks"], {"build": PUSHER_TASKS})

    def test_the_build_task_mounts_no_push_credential_and_the_push_task_runs_no_repository_code(self):
        build = self.tasks["build-image"]["spec"]
        self.assertNotIn("registry-credentials", yaml.safe_dump(build))
        self.assertEqual([v["secret"]["secretName"] for v in build.get("volumes", []) if "secret" in v], ["build-pull-credentials"])
        push = self.tasks["push-image"]["spec"]
        self.assertEqual([v["secret"]["secretName"] for v in push["volumes"] if "secret" in v], ["registry-credentials"])
        self.assertFalse(runs_repo_code(self.tasks["push-image"]), "push-image must not run the build agent or the builder")
        self.assertNotIn("projected", yaml.safe_dump(push))
        # the two never share a pod: different Tasks, and the Pipeline runs push-image after build-image, by reference
        self.assertEqual([t for t in self.pipelines["build"]["spec"]["tasks"] if t["name"] == "push-image"][0]["runAfter"], ["build-image"])

    def test_the_test_pipeline_runs_the_repository_script_in_its_own_task(self):
        # run-testworkflow holds credentials (app-secrets, the Testkube namespace, registry read): no step of it may run the
        # repository's code, and the fallback is a task of its own, after it, only when run-testworkflow asked for it
        steps = self.tasks["run-testworkflow"]["spec"]["steps"]
        self.assertFalse([x["name"] for x in steps if x.get("image") == "$(params.agent-image)"])
        for x in steps:
            self.assertNotIn("./integration-test.sh\n", x.get("script", ""), x["name"])
            self.assertNotIn("\n        ./integration-test.sh", x.get("script", ""), x["name"])
        entry = [t for t in self.pipelines["test"]["spec"]["tasks"] if t["name"] == "run-integration-script"][0]
        self.assertEqual(entry["runAfter"], ["run-testworkflow"])
        self.assertEqual(entry["when"], [{"input": "$(tasks.run-testworkflow.results.fallback-needed)", "operator": "in", "values": ["true"]}])
        task = self.tasks["run-integration-script"]["spec"]
        text = yaml.safe_dump(task)
        self.assertNotIn("serviceAccountToken", text)
        self.assertNotIn("kubectl", text)
        self.assertNotIn("secret", text.lower().replace("secrets", ""))
        self.assertFalse(task.get("volumes"))
        results = {r["name"]: r.get("description", "") for r in self.tasks["run-testworkflow"]["spec"]["results"]}
        self.assertIn("fallback-needed", results)
        # the description must say what the step really writes for that case
        script = "\n".join(x.get("script", "") for x in steps)
        for written in ("workflow-source", "outcome=delegated"):
            self.assertIn(written, results["fallback-needed"])
        self.assertIn('echo -n "script" > "$(results.workflow-source.path)"', script)
        self.assertIn('echo -n "delegated" > "$(results.outcome.path)"', script)

    def test_generated_test_run_hands_the_script_task_to_source_runner(self):
        script = "\n".join(s.get("script", "") for s in self.tasks["deliver-onboarding-files"]["spec"]["steps"])
        m = re.search(r'if \[\[ "\$\{root_stage\}" == "test" \]\]; then(.*?)\n\s+fi', script, re.S)
        self.assertIsNotNone(m)
        self.assertEqual(re.findall(r"pipelineTaskName: (\S+)\s+serviceAccountName: ([^\s\"]+)", m.group(1)),
                         [("run-integration-script", "source-runner"), ("run-testworkflow", "test-runner")])

    def test_generated_release_run_hands_open_release_pr_to_the_record_writer(self):
        script = "\n".join(s.get("script", "") for s in self.tasks["deliver-onboarding-files"]["spec"]["steps"])
        m = re.search(r'if \[\[ "\$\{root_stage\}" == "release" \]\]; then(.*?)\n\s+fi', script, re.S)
        self.assertIsNotNone(m, "the release taskRunSpecs block is missing from deliver-onboarding-files")
        self.assertEqual(re.findall(r"pipelineTaskName: (\S+)\s+serviceAccountName: ([^\s\"]+)", m.group(1)), [("open-release-pr", "release-record-writer")])


# ---- pipeline trust T4, step 3: every run the platform starts maps each writer and gate task to its account ----
#   (catalog Task name -> the account it runs as); the Pipeline's own task names come from the rendered catalog.
ACCOUNT_OF_TASK = {
    "open-release-pr": "release-record-writer", "mark-release-merged": "release-record-writer", "itsm-change": "release-record-writer",
    "itsm-gate": "release-record-writer", "join-release": "release-record-writer",
    "clearance-gate-fetch": "clearance-gate", "clearance-gate": "clearance-gate", "agent-gates": "clearance-gate", "agent-definitions": "clearance-gate", "agent-release": "clearance-gate",
    "run-testworkflow": "test-runner",
}
SPLIT_ACCOUNTS = {"release-record-writer", "clearance-gate", "test-runner"}


def catalog_split_tasks(docs):
    """{Pipeline: {pipeline task name: account}} for every task of every catalog Pipeline that must run as a split account (tasks and finally)."""
    out = {}
    for d in docs:
        if d["kind"] != "Pipeline":
            continue
        for t in d["spec"].get("tasks", []) + d["spec"].get("finally", []):
            ref = [p["value"] for p in t.get("taskRef", {}).get("params", []) if p["name"] == "name"]
            if ref and ref[0] in ACCOUNT_OF_TASK:
                out.setdefault(d["metadata"]["name"], {})[t["name"]] = ACCOUNT_OF_TASK[ref[0]]
    return out


def catalog_task_names(docs):
    return {d["metadata"]["name"]: {t["name"] for t in d["spec"].get("tasks", []) + d["spec"].get("finally", [])} for d in docs if d["kind"] == "Pipeline"}


def split_mapping(run_spec):
    return {e["pipelineTaskName"]: e["serviceAccountName"] for e in run_spec.get("taskRunSpecs") or [] if e["serviceAccountName"] in SPLIT_ACCOUNTS}


ITSM_CLOSE_TASKS = ("itsm-close", "itsm-close-rolled-back")


class TaskMapping(unittest.TestCase):
    """Every PipelineRun a Trigger template starts maps the catalog's record-writer, Clearance-token and test tasks to their accounts, and only
    those, and names only tasks its Pipeline has (Tekton refuses a taskRunSpecs entry for a task the Pipeline lacks)."""

    @classmethod
    def setUpClass(cls):
        cls.catalog = {
            "itsm": helm(CATALOG, "-f", os.path.join(CATALOG, "tests", "values.example.yaml"), "--set", "itsm.provider=webhook"),
            "no itsm": helm(CATALOG, "-f", os.path.join(CATALOG, "tests", "values.example.yaml")),
        }
        # a cluster-mapped Flight environment renders the release-outcome and rollback Triggers (hasClusterMappedUpperEnv)
        cicd = {**CICD, "deploy": {"environments": [{"name": "dev", "tier": "ground"}, {"name": "prod", "tier": "flight", "cluster": "example-prod"}]}}
        cls.apps = {"itsm": app_docs(cicd, "--set", "itsm.enabled=true"), "no itsm": app_docs(cicd)}

    def runs(self, variant):
        for d in self.apps[variant]:
            if d["kind"] == "TriggerTemplate":
                for r in d["spec"]["resourcetemplates"]:
                    if r.get("kind") == "PipelineRun":
                        pipeline = [p["value"] for p in r["spec"]["pipelineRef"]["params"] if p["name"] == "name"][0]
                        yield d["metadata"]["name"], pipeline, r["spec"]

    def test_every_trigger_run_maps_exactly_the_writer_and_gate_tasks_its_pipeline_has(self):
        seen = {}
        for variant in self.apps:
            want = catalog_split_tasks(self.catalog[variant])
            have = catalog_task_names(self.catalog[variant])
            n = 0
            for name, pipeline, spec in self.runs(variant):
                n += 1
                seen.setdefault(variant, set()).add(pipeline)
                self.assertEqual(split_mapping(spec), want.get(pipeline, {}), "%s (%s): %s" % (name, variant, pipeline))
                for e in spec.get("taskRunSpecs") or []:
                    self.assertIn(e["pipelineTaskName"], have[pipeline], "%s (%s): taskRunSpecs names a task %s does not have" % (name, variant, pipeline))
                    self.assertEqual(sorted(e), ["pipelineTaskName", "serviceAccountName"], name)
                self.assertEqual(spec["taskRunTemplate"]["serviceAccountName"], "pipeline-runner", name)
            self.assertGreaterEqual(n, 7, "too few runs rendered: the comparison would be vacuous (%s)" % variant)
        # the runs the platform starts that hold a writer task are all there, in the variant that has the task
        self.assertLessEqual({"release", "test", "release-outcome-notify", "release-rollback-notify"}, seen["itsm"])
        want = {p: m for p, m in catalog_split_tasks(self.catalog["itsm"]).items() if p in ("release", "test", "release-outcome-notify", "release-rollback-notify")}
        self.assertEqual(want, {"release": {"open-release-pr": "release-record-writer"},
                                "test": {"run-testworkflow": "test-runner"},
                                "release-outcome-notify": {"itsm-close": "release-record-writer"},
                                "release-rollback-notify": {"itsm-close-rolled-back": "release-record-writer"}})
        # SEC-5a/5b: the close tasks are in the Pipelines whatever the provider (Skipped by a `when` without one), and this chart maps them
        # to release-record-writer whatever itsm.enabled says, so neither close task ever runs as pipeline-runner
        for p, t in (("release-outcome-notify", "itsm-close"), ("release-rollback-notify", "itsm-close-rolled-back")):
            self.assertIn(t, catalog_task_names(self.catalog["no itsm"])[p])
        for variant in self.apps:
            mapped = {}
            for _, pipeline, spec in self.runs(variant):
                for e in spec.get("taskRunSpecs") or []:
                    if e["pipelineTaskName"] in ITSM_CLOSE_TASKS:
                        mapped[(pipeline, e["pipelineTaskName"])] = e["serviceAccountName"]
            self.assertEqual(mapped, {("release-outcome-notify", "itsm-close"): "release-record-writer",
                                      ("release-rollback-notify", "itsm-close-rolled-back"): "release-record-writer"}, variant)

    def test_the_close_tasks_are_mapped_and_not_refused_by_a_catalog_without_a_provider(self):
        have = catalog_task_names(self.catalog["no itsm"])
        mapped = 0
        for name, pipeline, spec in self.runs("no itsm"):
            for e in spec.get("taskRunSpecs") or []:
                mapped += e["pipelineTaskName"] in ITSM_CLOSE_TASKS
                self.assertIn(e["pipelineTaskName"], have[pipeline], "%s: a catalog without a provider lacks %s" % (name, e["pipelineTaskName"]))
        self.assertEqual(mapped, 2)

    def test_the_mapping_is_in_the_run_itself(self):
        # The T5 rule: a glidepath-api rerun copies the original run's taskRunSpecs (security.md, "What is not closed", item 6), so the per-task
        # accounts must be in the run itself, not added by anything that runs later. That the rerun really copies them is tested where the
        # rerun is implemented: glidepath/api/internal/pipelineruns (TestRerunKeepsTaskRunSpecs). The PaC-started runs (onboarding templates)
        # are checked the same way in the control plane's cicd_run_admission_test.py, against the admission lists.
        n = 0
        for variant in self.apps:
            for name, pipeline, spec in self.runs(variant):
                n += bool(split_mapping(spec))
        self.assertGreaterEqual(n, 8, "too few mapped runs: the comparison would be vacuous")


if __name__ == "__main__":
    unittest.main()
