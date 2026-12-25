#!/usr/bin/env python3
"""A removed app's pipeline namespace is deleted with the app, and by nothing else (OFF-2), on a real Argo CD.

Runs in .github/workflows/offboarding-kind.yaml against an empty kind cluster (the current kubectl context, which must
be kind-offboarding). Never run it anywhere else.

What is real: Argo CD, the glidepath-app chart, and the tenant-onboarding ApplicationSet and platform-onboarding
AppProject of glidepath-control-plane, both as they were before OFF-2 (BEFORE, by commit) and as they are in this
checkout. Argo CD reads them from git repositories served by git_server.py.

What stands in:
  - The apps are checks-only repositories (a cicd.yaml without `build`), onboarded with registerPipelinesAsCode=false. The
    chart then renders ServiceAccounts, RBAC, ConfigMaps and a TriggerTemplate. It leaves out what needs the second Argo CD
    instance (argocd-apps), a storage class or GitHub: the AppProjects, the ApplicationSets, the PVC and the bootstrap Job.
    The Namespace template has no condition, so it renders the same for every app.
  - The Tekton kind the chart renders gets a CRD that accepts anything. No Tekton controller runs, so what Tekton's,
    Chains' and Results' finalizers do is NOT tested; a ConfigMap with a finalizer shows what a stuck one does.
  - argocd-cm: timeout.reconciliation is 15s, so a push is seen soon.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
BEFORE = "2e3616115547a7ffa15067381d6a7c6f8b741066"  # the last main without OFF-2
PORT = 8418
APPSET = "glidepath-tenant-onboarding"
SYNC_OPTIONS = "argocd.argoproj.io/sync-options"
TRACKING = "argocd.argoproj.io/tracking-id"
LABELS = {
    "hangar.io/managed-secrets": "true",
    **{f"pod-security.kubernetes.io/{m}": "baseline" for m in ("enforce", "warn", "audit")},
    **{f"pod-security.kubernetes.io/{m}-version": "latest" for m in ("enforce", "warn", "audit")},
}


def run(*args, stdin=None, check=True, cwd=None):
    p = subprocess.run(args, input=stdin, capture_output=True, text=True, cwd=cwd)
    if check and p.returncode != 0:
        raise SystemExit(f"FAIL {' '.join(args)[:200]}\n{p.stdout[-2000:]}\n{p.stderr[-2000:]}")
    return p


def get(kind, name, ns=None):
    """The live object, or None when the API server says it does not exist. Any other error stops the test."""
    p = run("kubectl", "get", kind, name, *(["-n", ns] if ns else []), "-o", "json", check=False)
    if p.returncode == 0:
        return json.loads(p.stdout)
    if "(NotFound)" in p.stderr:
        return None
    raise SystemExit(f"FAIL get {kind} {name}: {p.stderr}")


def apply(docs):
    run("kubectl", "apply", "-f", "-", stdin=yaml.safe_dump_all(docs))


def say(text):
    print(f"[{time.strftime('%H:%M:%S')}] {text}", flush=True)


def check(ok, text):
    say(("ok   " if ok else "FAIL ") + text)
    if not ok:
        raise SystemExit(1)


def wait(text, cond, timeout=240):
    start = time.time()
    while time.time() - start < timeout:
        if cond():
            say(f"ok   {text} ({time.time() - start:.0f}s)")
            return
        time.sleep(3)
    check(False, f"{text}: not within {timeout}s")


def progress(obj):
    """One line on how far an object's removal is; for an Application also on the sync that can hold it up."""
    if obj is None:
        return "gone"
    text = "deleting" if obj["metadata"].get("deletionTimestamp") else "not deleted yet"
    if obj["kind"] == "Application":
        state = obj.get("status", {}).get("operationState") or {}
        text += (f"; sync {'in progress' if obj.get('operation') else 'not in progress'}, last {state.get('phase')}, "
                 f"retries {state.get('retryCount', 0)}: {' '.join(state.get('message', '').split())[:400]}")
    return text


def watch_removal(objects, timeout):
    """Wait until all the objects are gone, and print each change on the way with the seconds since the start."""
    start, seen = time.time(), {}
    while time.time() - start < timeout:
        for name, ref in objects.items():
            now = "gone" if seen.get(name) == "gone" else progress(get(*ref))
            if seen.get(name) != now:
                seen[name] = now
                say(f"     +{time.time() - start:.0f}s {name}: {now}")
        if all(state == "gone" for state in seen.values()):
            say(f"ok   all gone: {', '.join(objects)} ({time.time() - start:.0f}s)")
            return
        time.sleep(2)
    check(False, f"not gone within {timeout}s: {', '.join(n for n, state in seen.items() if state != 'gone')}")


# --- the fixture repositories ------------------------------------------------------------------------------------------

class Repo:
    def __init__(self, root, name):
        self.bare = os.path.join(root, "fixture-org", name + ".git")
        self.work = tempfile.mkdtemp()
        run("git", "init", "-q", "--bare", "-b", "main", self.bare)
        run("git", "init", "-q", "-b", "main", self.work)

    def push(self, message):
        git = ["git", "-C", self.work, "-c", "user.name=ci", "-c", "user.email=ci@example.com"]
        run(*git, "add", "-A")
        run(*git, "commit", "-q", "--allow-empty", "-m", message)
        run(*git, "push", "-q", self.bare, "main")

    def write(self, path, text):
        full = os.path.join(self.work, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w") as f:
            f.write(text)


def test_configmap(name, data):
    return ("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: " + name +
            '\n  namespace: {{ include "glidepath-app.namespace" . }}\ndata: ' + json.dumps(data) + "\n")


class Platform:
    """The glidepath repository Argo CD reads, and the ApplicationSet applied from the same tree."""

    def __init__(self, root, base, before):
        self.repo, self.base, self.rev = Repo(root, "glidepath"), base, 0
        self.trees = {"before": before, "after": os.path.join(ROOT, "charts")}

    def push_chart(self, tree, drop_namespace=False, prunable=True, sync_options=None):
        self.rev += 1
        dest = os.path.join(self.repo.work, "charts")
        shutil.rmtree(dest, ignore_errors=True)
        shutil.copytree(os.path.join(self.trees[tree], "glidepath-app"), os.path.join(dest, "glidepath-app"))
        templates = os.path.join(dest, "glidepath-app", "templates")
        # Says in the cluster which push was synced last, and (prunable) proves that pruning runs.
        self.repo.write(os.path.join(templates, "zz-rev.yaml"), test_configmap("off2-rev", {"rev": str(self.rev)}))
        if prunable:
            self.repo.write(os.path.join(templates, "zz-prunable.yaml"), test_configmap("off2-prunable", {}))
        if drop_namespace:
            os.unlink(os.path.join(templates, "namespace.yaml"))
        if sync_options:
            path = os.path.join(templates, "namespace.yaml")
            text = open(path).read()
            line = f"    {SYNC_OPTIONS}: Prune=false\n"
            check(text.count(line) == 1, "the template has the annotation line to change")
            self.repo.write(path, text.replace(line, f"    {SYNC_OPTIONS}: {sync_options}\n"))
        self.repo.push(f"rev {self.rev}: {tree}")

    def render_control_plane(self, tree):
        out = run("helm", "template", "glidepath-control-plane", os.path.join(self.trees[tree], "glidepath-control-plane"),
                  "--set", "clusterName=fixture-dev", "--set", f"platformCicdRepoUrl={self.base}/glidepath.git",
                  "--set", f"tenantsRepoUrl={self.base}/tenants.git",
                  "--show-only", "templates/argocd/tenant-onboarding-applicationset.yaml",
                  "--show-only", "templates/argocd/onboarding-appproject.yaml").stdout
        docs = [d for d in yaml.safe_load_all(out) if d]
        for d in docs:
            if d["kind"] == "AppProject":  # the chart allows https://github.com/<owner>/*
                d["spec"]["sourceRepos"].append(f"{self.base}/*")
        return docs

    def apply_control_plane(self, tree):
        apply(self.render_control_plane(tree))

    def push_control_plane(self, note, with_appset=True):
        """The rendered control plane as plain manifests, for the Application that stands in for glidepath-control-plane."""
        docs = [d for d in self.render_control_plane("after") if with_appset or d["kind"] != "ApplicationSet"]
        docs.append({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "off2-note", "namespace": "argocd"}, "data": {"note": note}})
        self.repo.write("control-plane/all.yaml", yaml.safe_dump_all(docs))
        self.repo.push(f"control plane: {note}")


def main():
    context = run("kubectl", "config", "current-context").stdout.strip()
    check(context == "kind-offboarding", f"the kubectl context is this test's own kind cluster ({context})")
    node = run("kubectl", "get", "nodes", "-o", "name").stdout.split()[0].split("/")[1]
    host = run("docker", "exec", node, "ip", "-4", "route", "show", "default").stdout.split()[2]  # the runner, seen from the node
    base = f"http://{host}:{PORT}/fixture-org"

    before = tempfile.mkdtemp()
    subprocess.run(f"git -C '{ROOT}' archive {BEFORE} charts | tar -x -C '{before}'", shell=True, check=True)
    check(not os.path.exists(f"{before}/charts/glidepath-app/templates/namespace.yaml"), "BEFORE has no namespace template")

    git_root = tempfile.mkdtemp()
    platform, tenants, repos = Platform(git_root, base, f"{before}/charts"), Repo(git_root, "tenants"), {}
    server = subprocess.Popen([sys.executable, os.path.join(HERE, "git_server.py"), git_root, str(PORT)])

    def ns(app):
        return f"app-{app}-cicd"

    def add_tenant(app):
        repos[app] = Repo(git_root, app)
        repos[app].write("cicd.yaml", "apiVersion: platform/v1\nkind: PipelineConfig\n")
        repos[app].push("cicd.yaml")
        tenants.write(f"tenants/{app}/identity.yaml", yaml.safe_dump({"platformIdentity": {
            "appName": app, "type": "app", "gitopsRepoUrl": "", "appRepoUrl": f"{base}/{app}.git",
            "githubOwner": "fixture-org", "catalogNamespace": "platform-catalog", "registerPipelinesAsCode": False}}))
        tenants.push(f"add {app}")

    def refresh_appset():
        run("kubectl", "-n", "argocd", "annotate", "applicationset", APPSET, "--overwrite",
            "argocd.argoproj.io/application-set-refresh=true")

    def remove_tenant(app):
        shutil.rmtree(os.path.join(tenants.work, "tenants", app))
        tenants.push(f"remove {app}")
        refresh_appset()

    def application(app):
        return get("applications.argoproj.io", f"{app}-cicd", "argocd")

    def uid(app):
        n = get("namespace", ns(app))
        return n and n["metadata"]["uid"]

    def option(app):
        return (get("namespace", ns(app))["metadata"].get("annotations") or {}).get(SYNC_OPTIONS)

    def synced(app):
        """The newest push has been synced into the app's namespace, and that operation ended well."""
        cm = get("configmap", "off2-rev", ns(app))
        op = ((application(app) or {}).get("status") or {}).get("operationState") or {}
        return bool(cm) and cm["data"]["rev"] == str(platform.rev) and op.get("phase") == "Succeeded"

    def intact(app, before_uid, when):
        n = get("namespace", ns(app))
        check(bool(n) and n["metadata"]["uid"] == before_uid and n["status"]["phase"] == "Active", f"{when}: {ns(app)} has the same UID and is Active")
        labels = n["metadata"]["labels"]
        check(all(labels.get(k) == v for k, v in LABELS.items()), f"{when}: {ns(app)} has its seven labels")

    def gone(app, timeout=240):
        wait(f"Application {app}-cicd is gone", lambda: application(app) is None, timeout)

    try:
        # Any kind the chart renders that the cluster does not serve gets a CRD that accepts anything.
        tenant_values = tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False)
        tenant_values.write(yaml.safe_dump({"platformIdentity": {
            "appName": "x", "type": "app", "gitopsRepoUrl": "", "appRepoUrl": f"{base}/x.git", "githubOwner": "fixture-org",
            "catalogNamespace": "platform-catalog", "registerPipelinesAsCode": False}, "platformCicdRepoUrl": f"{base}/glidepath.git"}))
        tenant_values.close()
        kinds = set()
        for tree in platform.trees.values():
            out = run("helm", "template", "x-cicd", os.path.join(tree, "glidepath-app"), "-f", tenant_values.name).stdout
            kinds |= {(d["apiVersion"], d["kind"]) for d in yaml.safe_load_all(out) if d}
        stubs = []
        for api, kind in sorted(kinds):
            group, _, version = api.rpartition("/")
            if group.endswith(".tekton.dev"):
                plural = kind.lower() + "s"
                stubs.append({"apiVersion": "apiextensions.k8s.io/v1", "kind": "CustomResourceDefinition",
                              "metadata": {"name": f"{plural}.{group}"},
                              "spec": {"group": group, "scope": "Namespaced", "names": {"kind": kind, "plural": plural},
                                       "versions": [{"name": version, "served": True, "storage": True, "schema": {
                                           "openAPIV3Schema": {"type": "object", "x-kubernetes-preserve-unknown-fields": True}}}]}})
        apply(stubs)
        say("stub CRDs: " + ", ".join(s["metadata"]["name"] for s in stubs))

        say("--- before OFF-2: Argo CD makes the namespaces (CreateNamespace=true, managedNamespaceMetadata)")
        old = ["alpha", "beta", "gamma", "delta"]
        platform.push_chart("before")
        for app in old:
            add_tenant(app)
        platform.apply_control_plane("before")
        uids = {}
        for app in old:
            wait(f"{app}-cicd is synced", lambda: synced(app), 400)
            uids[app] = uid(app)
            intact(app, uids[app], "before")
            check(TRACKING not in get("namespace", ns(app))["metadata"].get("annotations", {}), f"before: Argo CD does not track {ns(app)}")
            run("kubectl", "-n", ns(app), "create", "configmap", "made-by-hand")

        say("--- 4. negative control: without the change, the namespace survives the app")
        remove_tenant("beta")
        gone("beta")
        time.sleep(30)
        check(get("serviceaccount", "pipeline-runner", ns("beta")) is None, "the cascade ran: beta's pipeline-runner is gone")
        intact("beta", uids["beta"], "without OFF-2, app removed")

        say("--- 1. the chart takes the existing namespaces over: first with the old ApplicationSet, then with the new one")
        for step in ("new chart, old ApplicationSet", "new chart, new ApplicationSet"):
            if step.endswith("new ApplicationSet"):
                platform.apply_control_plane("after")
                wait("the Applications have neither CreateNamespace nor managedNamespaceMetadata", lambda: all(
                    not {"syncOptions", "managedNamespaceMetadata"} & set(application(a)["spec"]["syncPolicy"]) for a in ("alpha", "gamma", "delta")))
            platform.push_chart("after")
            for app in ("alpha", "gamma", "delta"):
                wait(f"{app}-cicd is synced", lambda: synced(app))
                intact(app, uids[app], step)
                check(TRACKING in get("namespace", ns(app))["metadata"]["annotations"], f"{step}: Argo CD tracks {ns(app)}")
                check(option(app) == "Prune=false", f"{step}: {ns(app)} is annotated Prune=false")
                check(get("configmap", "made-by-hand", ns(app)) is not None, f"{step}: what was in {ns(app)} is still there")
                wait(f"{app}-cicd is Synced", lambda: application(app)["status"]["sync"]["status"] == "Synced")

        say("--- 3. deleting the Application deletes the namespace, although it says Prune=false")
        remove_tenant("gamma")
        gone("gamma")
        check(uid("gamma") is None, f"{ns('gamma')} is gone (it was gone before Argo CD let go of the Application)")

        say("--- 3b. a finalizer that nobody clears holds both; clearing it lets both go")
        run("kubectl", "-n", ns("delta"), "patch", "configmap", "made-by-hand", "--type=merge", "-p",
            json.dumps({"metadata": {"finalizers": ["glidepath.test/held"]}}))
        remove_tenant("delta")
        wait(f"{ns('delta')} is Terminating", lambda: get("namespace", ns("delta"))["status"]["phase"] == "Terminating")
        time.sleep(45)
        check(uid("delta") == uids["delta"] and application("delta") is not None, "45s later the namespace and the Application are both still there")
        run("kubectl", "-n", ns("delta"), "patch", "configmap", "made-by-hand", "--type=merge", "-p", '{"metadata":{"finalizers":null}}')
        gone("delta")
        check(uid("delta") is None, f"{ns('delta')} is gone")

        say("--- a new app: the chart makes the namespace, without CreateNamespace")
        add_tenant("epsilon")
        refresh_appset()
        wait("epsilon-cicd is synced", lambda: synced("epsilon"))
        uids["epsilon"] = uid("epsilon")
        intact("epsilon", uids["epsilon"], "new app")

        say("--- 2. the chart loses the Namespace template: automated prune runs and leaves the namespace")
        for app in ("alpha", "epsilon"):
            check(get("configmap", "off2-prunable", ns(app)) is not None, f"{ns(app)} has the object that will be pruned")
        platform.push_chart("after", drop_namespace=True, prunable=False)
        for app in ("alpha", "epsilon"):
            wait(f"{app}-cicd is synced without the template", lambda: synced(app))
            wait(f"pruning ran in {ns(app)}", lambda: get("configmap", "off2-prunable", ns(app)) is None)
            intact(app, uids[app], "template dropped, first sync")
        time.sleep(60)  # self-heal and periodic syncs
        platform.push_chart("after", drop_namespace=True, prunable=False)
        for app in ("alpha", "epsilon"):
            wait(f"{app}-cicd is synced without the template again", lambda: synced(app))
            intact(app, uids[app], "template dropped, later syncs")
            check(option(app) == "Prune=false", f"template dropped: {ns(app)} is still annotated Prune=false")
        say(f"     sync status of alpha-cicd meanwhile: {application('alpha')['status']['sync']['status']}")

        say("--- undo: with Delete=false added, the namespace stays when the app is removed")
        platform.push_chart("after", sync_options="Prune=false,Delete=false")
        wait("epsilon-cicd is synced", lambda: synced("epsilon"))
        check(option("epsilon") == "Prune=false,Delete=false", "epsilon's namespace has both options")
        remove_tenant("epsilon")
        gone("epsilon")
        time.sleep(30)
        intact("epsilon", uids["epsilon"], "undo in place, app removed")

        say("--- observed, not asserted: a plain revert of OFF-2 (old chart, old ApplicationSet) on a live app")
        platform.push_chart("after")
        wait("alpha-cicd is synced", lambda: synced("alpha"))
        check(option("alpha") == "Prune=false", "alpha's namespace is as OFF-2 leaves it")
        platform.push_chart("before")
        platform.apply_control_plane("before")
        for when in ("the revert", "the next commit after the revert"):
            wait(f"alpha-cicd is synced after {when}", lambda: synced("alpha"))
            time.sleep(60)  # self-heal and periodic syncs
            n = get("namespace", ns("alpha"))
            if n is None or n["metadata"]["uid"] != uids["alpha"]:
                say(f"OBSERVED after {when}: the live app's namespace was DELETED")
                break
            notes = n["metadata"].get("annotations") or {}
            say(f"OBSERVED after {when}: the live app's namespace was KEPT, {n['status']['phase']}, sync-options "
                f"{notes.get(SYNC_OPTIONS)}, tracked by Argo CD: {TRACKING in notes}")
            platform.push_chart("before")
        remove_tenant("alpha")
        gone("alpha")
        time.sleep(30)
        say("OBSERVED after the revert, app removed: its namespace was " + ("KEPT" if uid("alpha") == uids["alpha"] else "DELETED"))
        say("--- 5. the ApplicationSet itself: Argo CD asks before it prunes or deletes it")
        platform.push_chart("after")
        platform.apply_control_plane("after")
        for app in ("eta", "theta"):
            add_tenant(app)
        refresh_appset()
        for app in ("eta", "theta"):
            wait(f"{app}-cicd is synced", lambda: synced(app))
            uids[app] = uid(app)

        def still_there(when):
            check(get("applicationsets.argoproj.io", APPSET, "argocd") is not None, f"{when}: the ApplicationSet is still there")
            for app in ("eta", "theta"):
                check("deletionTimestamp" not in application(app)["metadata"], f"{when}: {app}-cicd is not being deleted")
                intact(app, uids[app], when)

        def owner():
            return get("applications.argoproj.io", "control-plane", "argocd")

        def owner_note():
            return ((get("configmap", "off2-note", "argocd") or {}).get("data") or {}).get("note")

        def confirm():
            run("kubectl", "-n", "argocd", "annotate", "applications.argoproj.io", "control-plane", "--overwrite",
                "argocd.argoproj.io/deletion-approved=" + time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))

        # The Application that owns it, with the sync policy hangar-dev's glidepath-control-plane has: self-heal, no automated prune.
        platform.push_control_plane("first")
        apply([{"apiVersion": "argoproj.io/v1alpha1", "kind": "Application",
                "metadata": {"name": "control-plane", "namespace": "argocd", "finalizers": ["resources-finalizer.argocd.argoproj.io"]},
                "spec": {"project": "default", "source": {"repoURL": f"{base}/glidepath.git", "targetRevision": "main", "path": "control-plane"},
                         "destination": {"server": "https://kubernetes.default.svc", "namespace": "argocd"},
                         "syncPolicy": {"automated": {"selfHeal": True}}}}])
        wait("control-plane is Synced", lambda: owner_note() == "first" and owner().get("status", {}).get("sync", {}).get("status") == "Synced")
        live = get("applicationsets.argoproj.io", APPSET, "argocd")["metadata"]["annotations"]
        check(live.get(SYNC_OPTIONS) == "Prune=confirm,Delete=confirm" and TRACKING in live, "the ApplicationSet is tracked and annotated")
        still_there("control-plane synced")

        platform.push_control_plane("dropped", with_appset=False)
        wait("the sync that no longer finds the ApplicationSet waits for confirmation", lambda: "confirmation" in (
            (owner().get("status", {}).get("operationState") or {}).get("message") or ""))
        time.sleep(30)
        still_there("ApplicationSet dropped from the chart, not confirmed")
        confirm()
        wait("after the confirmation that sync ends", lambda: owner_note() == "dropped" and owner()["status"]["operationState"]["phase"] == "Succeeded")
        still_there("confirmed, but without automated prune")
        platform.push_control_plane("restored")
        wait("control-plane is Synced again", lambda: owner_note() == "restored" and owner()["status"]["sync"]["status"] == "Synced")

        tenants.write("tenants/theta/identity.yaml", "")
        tenants.push("theta's identity file is emptied")
        refresh_appset()
        time.sleep(45)
        still_there("an identity file emptied")
        conditions = get("applicationsets.argoproj.io", APPSET, "argocd").get("status", {}).get("conditions") or []
        check(any(c["type"] == "ErrorOccurred" and c["status"] == "True" for c in conditions), "the ApplicationSet reports an error")
        run("git", "-C", tenants.work, "checkout", "-q", "HEAD~1", "--", "tenants/theta/identity.yaml")
        tenants.push("theta's identity file is repaired")

        run("kubectl", "-n", "argocd", "delete", "applications.argoproj.io", "control-plane", "--wait=false")
        time.sleep(45)
        check(owner() is not None, "45s after its deletion, control-plane waits (the earlier confirmation does not count)")
        still_there("the owning Application deleted, not confirmed")
        # Longer than the general limit, for this step only. Argo CD does not start to delete an Application while a sync
        # of it is running or waiting for its next retry. Emptying theta's identity file above also dropped its
        # registerPipelinesAsCode=false, so theta's sync now fails here, and it keeps retrying that revision after the
        # repair: 5 retries, 10+20+40+80+160 = 310s, plus the attempts. eta, whose sync is fine, shows the difference.
        # The AppProject can then wait for one more resync (15s here). watch_removal prints when each object goes.
        confirm()
        watch_removal({
            "control-plane": ("applications.argoproj.io", "control-plane", "argocd"),
            "ApplicationSet": ("applicationsets.argoproj.io", APPSET, "argocd"),
            "AppProject": ("appprojects.argoproj.io", "platform-onboarding", "argocd"),
            **{f"{app}-cicd": ("applications.argoproj.io", f"{app}-cicd", "argocd") for app in ("eta", "theta")},
            **{ns(app): ("namespace", ns(app)) for app in ("eta", "theta")},
        }, timeout=480)
        say("PASS")
    finally:
        server.terminate()


if __name__ == "__main__":
    main()
