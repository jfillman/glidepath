#!/usr/bin/env python3
"""Orchestrated gates, GO-3: the gate-orchestrator Pipeline's Tasks (plan, run-gates, finalize) as rendered, run as the real bash against
fakes of everything outside them: the broker's /promoter-token, GitHub's check-run API, glidepath-api's /children and /gate-plan routes
(which, like GO-1's, accept a registration only for a child that exists with that uid), and kubectl (a state file of PipelineRuns whose
children progress each time they are listed). What is shown:

  - the Pipeline, the fixed names glidepath-api and the broker check, the tokens each Task mounts, the account it runs as;
  - a no-op PR: every check neutral (n/a), no child run created, image-promotion neutral with promotion on (S-1);
  - an image release: every gate runs; each child is created PENDING, registered, and only then started; at most `parallelism` at once;
    clearance-gate's child is created after every other child has ended; each check goes in_progress and then to the child's outcome;
  - a child that fails: its check run fails, the others pass; a child that cannot be registered is never started and its check fails;
  - a refused n/a claim is a failed check, never a neutral one;
  - a superseded head (at plan time, and while running) and a SIGTERM: children cancelled, open checks cancelled;
  - a retest: a gate that is success in glidepath-api's ledger and whose newest check run of this App on the head is green is skipped, clearance-gate re-runs unless all are skipped;
  - finalize concludes what is still open and cancels unfinished children;
  - the table of child shapes equals what the fan-out gitops templates pass each gate.

Run:  python3 charts/glidepath-catalog/tests/gate_orchestrator_test.py     (needs helm, pyyaml, jq, curl)
"""
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import tempfile
import threading
import time
import unittest
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
CHART = os.path.join(ROOT, "charts", "glidepath-catalog")
VALUES = os.path.join(CHART, "tests", "values.example.yaml")
TEMPLATES = os.path.join(ROOT, "charts", "glidepath-app", "files", "onboarding-templates", "gitops-repo")
NS = "app-sample-cicd"
OWNER, REPO = "example-org", "gitops-sample"
REPO_URL = "https://github.com/%s/%s" % (OWNER, REPO)
SHA = "b01565a54f78f0f28d13ec2a2fca114b3f9b3569"
NEWSHA = "c11565a54f78f0f28d13ec2a2fca114b3f9b3570"
PARENT, PARENT_UID = "gates-abcde", "11111111-2222-3333-4444-555555555555"
OUR_APP = 77
CLASSIFY_RESULT = "gate-table"


def helm(*extra):
    r = subprocess.run(["helm", "template", "t", CHART, "-f", VALUES, "--namespace", "platform-catalog", *extra], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return [d for d in yaml.safe_load_all(r.stdout) if d]


def by_name(docs, kind, name):
    return [d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name][0]


FAKE_KUBECTL = r'''#!/usr/bin/env python3
import json, os, sys, uuid, fcntl
S = os.environ["FAKE_STATE"]; EV = os.environ["FAKE_EVENTS"]
def ev(**kw):
    with open(EV, "a") as f: f.write(json.dumps(kw) + "\n")
def load():
    return json.load(open(S)) if os.path.exists(S) else {"runs": {}}
def save(st): json.dump(st, open(S, "w"))
a = sys.argv[1:]
if any(x.startswith("--request-timeout") for x in a):  # as in a pod: the flag makes kubectl ignore the in-cluster config
    print("The connection to the server localhost:8080 was refused", file=sys.stderr); sys.exit(1)
st = load()
if a[0] == "get" and a[1] == "pipelinerun" and "-o" in a and a[a.index("-o") + 1].startswith("jsonpath"):
    print(os.environ.get("FAKE_PARENT_UID", "")); sys.exit(0)
def fails(what):  # FAKE_<what>_FAILS=<n>: the first n calls fail
    n = int(os.environ.get("FAKE_%s_FAILS" % what, "0")); k = "n_" + what
    st[k] = st.get(k, 0) + 1; save(st)
    if st[k] <= n: print("boom", file=sys.stderr); sys.exit(1)
if a[0] == "get" and a[1] == "pipelineruns":
    fails("LIST")
    out = json.load(open(os.environ["FAKE_OUTCOMES"])) if os.path.exists(os.environ.get("FAKE_OUTCOMES", "")) else {}
    for n, r in st["runs"].items():
        s = r["spec"].get("status")
        if s in (None, "") and "done" not in r:
            r["tick"] = r.get("tick", 0) + 1
            gate = r["metadata"]["labels"]["hangar.io/gate"]
            if r["tick"] >= int(os.environ.get("FAKE_TICKS", "2")) and out.get(gate) != "hang":
                o = out.get(gate, "success")
                r["status"] = {"conditions": [{"type": "Succeeded", "status": "True" if o == "success" else "False",
                                               "reason": "Succeeded" if o == "success" else ("PipelineRunTimeout" if o == "timeout" else "Failed"), "message": "m"}]}
                r["done"] = True; ev(t="complete", gate=gate, child=n, outcome=o)
            else:
                r["status"] = {"conditions": [{"type": "Succeeded", "status": "Unknown", "reason": "Running"}]}
    save(st)
    print(json.dumps({"items": list(st["runs"].values())})); sys.exit(0)
if a[0] == "create":
    m = json.load(sys.stdin)
    if os.environ.get("FAKE_CREATE_FAILS") and m["metadata"]["generateName"].endswith("-" + os.environ["FAKE_CREATE_FAILS"] + "-"):
        print("admission webhook denied the request", file=sys.stderr); sys.exit(1)
    name = m["metadata"]["generateName"] + uuid.uuid4().hex[:5]
    m["metadata"]["name"] = name; m["metadata"]["uid"] = str(uuid.uuid4())
    st["runs"][name] = m; save(st)
    ev(t="create", gate=m["metadata"]["labels"]["hangar.io/gate"], child=name, status=m["spec"].get("status"), manifest=m)
    print(json.dumps(m)); sys.exit(0)
if a[0] == "patch":
    name = a[2]; p = json.loads(a[a.index("-p") + 1]); r = st["runs"].get(name)
    if r is None: print("not found", file=sys.stderr); sys.exit(1)
    if p["spec"]["status"] is not None: fails("CANCEL")
    if os.environ.get("FAKE_START_FAILS") and r["metadata"]["labels"]["hangar.io/gate"] == os.environ["FAKE_START_FAILS"] and p["spec"]["status"] is None:
        print("denied", file=sys.stderr); sys.exit(1)
    if p["spec"]["status"] is None:
        r["spec"].pop("status", None); ev(t="start", gate=r["metadata"]["labels"]["hangar.io/gate"], child=name)
    else:
        r["spec"]["status"] = p["spec"]["status"]
        r["status"] = {"conditions": [{"type": "Succeeded", "status": "False", "reason": "Cancelled", "message": "cancelled"}]}
        r["done"] = True; ev(t="cancel", gate=r["metadata"]["labels"]["hangar.io/gate"], child=name)
    save(st); sys.exit(0)
print("unexpected: " + " ".join(a), file=sys.stderr); sys.exit(2)
'''


FAKE_TIMEOUT = r'''#!/usr/bin/env bash
[[ "$1" == -k ]] && shift 2
exec perl -e 'alarm shift; exec @ARGV' "$@"
'''


class World:
    """The fakes of one scenario: a server for the broker, GitHub and glidepath-api, a fake kubectl, scratch files."""

    def __init__(self):
        self.dir = tempfile.mkdtemp(prefix="gate-orch-")
        self.state = os.path.join(self.dir, "state.json")
        self.events = os.path.join(self.dir, "events.jsonl")
        self.outcomes = os.path.join(self.dir, "outcomes.json")
        open(self.events, "w").close()
        os.makedirs(os.path.join(self.dir, "bin"))
        k = os.path.join(self.dir, "bin", "kubectl")
        with open(k, "w") as f:
            f.write(FAKE_KUBECTL)
        os.chmod(k, os.stat(k).st_mode | stat.S_IEXEC)
        if not shutil.which("timeout"):  # macOS: a stand-in for coreutils timeout (the toolbox has it)
            t = os.path.join(self.dir, "bin", "timeout")
            with open(t, "w") as f:
                f.write(FAKE_TIMEOUT)
            os.chmod(t, os.stat(t).st_mode | stat.S_IEXEC)
        for n in ("promoter", "orch"):
            with open(os.path.join(self.dir, n + "-token"), "w") as f:
                f.write("projected-%s-token" % n)
        self.checks = {}          # id -> check run
        self.next_id = 1000
        self.refuse_patch = set()  # check run names whose PATCH GitHub refuses (once each)
        self.register_delay = 0    # seconds glidepath-api takes to answer a registration
        self.extra_total = 0       # check runs GitHub counts but does not return (a second page)
        self.head = SHA
        self.ledger = None         # gate -> verdict on the head; None: what the runs recorded, the newest check that ended success or failure
        self.refuse_plan = False   # glidepath-api refuses gate-plan
        self.plan_verdicts = None  # gate -> (verdict, reason); default n/a, what glidepath-api answers for an accepted claim
        self.refuse_register = set()
        self.api_calls = []
        self.broker_calls = []
        self.tokens_seen = set()
        self.lock = threading.Lock()
        w = self

        class H(BaseHTTPRequestHandler):
            def log_message(self, *a): pass

            def _send(self, code, body):
                b = json.dumps(body).encode()
                self.send_response(code); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)

            def _body(self):
                n = int(self.headers.get("Content-Length") or 0)
                return json.loads(self.rfile.read(n) or b"{}")

            def do_POST(self):
                u = urlparse(self.path); b = self._body()
                auth = self.headers.get("Authorization", "")
                if u.path.endswith("/children"): time.sleep(w.register_delay)
                with w.lock:
                    if u.path == "/promoter-token":
                        w.broker_calls.append((auth, b))
                        if auth != "Bearer projected-promoter-token" or b != {"purpose": "gate-checks"}:
                            return self._send(403, {"error": "refused"})
                        return self._send(200, {"token": "gh-installation-token", "expires_at": "x"})
                    if u.path.startswith("/v1/apps/"):
                        w.api_calls.append((u.path, auth, b))
                        if auth != "Bearer projected-orch-token":
                            return self._send(401, {"error": "audience"})
                        m = re.match(r"^/v1/apps/sample/pipelineruns/(gates-[a-z0-9]+)/(children|gate-plan)$", u.path)
                        if not m:
                            return self._send(404, {})
                        if m.group(2) == "gate-plan":
                            if w.refuse_plan:
                                return self._send(403, {"error": "refused"})
                            na = b.get("notApplicable", [])
                            led = w.ledger
                            if led is None:
                                led = {re.sub(r"^Glidepath / (.*)-$", r"\1", c["name"]): c["conclusion"] for c in w.checks.values()
                                       if c["status"] == "completed" and c.get("conclusion") in ("success", "failure")}
                            vs = [{"gate": g, "verdict": (w.plan_verdicts or {}).get(g, ("n/a", ""))[0], "reason": (w.plan_verdicts or {}).get(g, ("n/a", ""))[1]} for g in na]
                            return self._send(200, {"sha": SHA, "verdicts": vs, "ledger": {},
                                                    "headVerdicts": {g: {"verdict": v, "run": "gates-x-" + g, "runCreated": "2026-12-15T00:00:00Z"} for g, v in led.items()}})
                        st = json.load(open(w.state)) if os.path.exists(w.state) else {"runs": {}}
                        r = st["runs"].get(b.get("name"))
                        if b.get("gate") in w.refuse_register:
                            return self._send(403, {"error": "refused: not registered"})
                        if not r or r["metadata"]["uid"] != b.get("uid") or r["metadata"]["ownerReferences"][0]["uid"] != PARENT_UID:
                            return self._send(403, {"error": "unknown child"})
                        w.ev(t="register", gate=b["gate"], child=b["name"])
                        return self._send(200, {"outcome": "registered"})
                    m = re.match(r"^/repos/%s/%s/check-runs$" % (OWNER, REPO), u.path)
                    if m:
                        if auth != "Bearer gh-installation-token":
                            return self._send(401, {})
                        w.next_id += 1
                        c = dict(b, id=w.next_id, app={"id": OUR_APP}); w.checks[c["id"]] = c
                        w.ev(t="check", id=c["id"], name=c["name"], status=c["status"], conclusion=c.get("conclusion"))
                        return self._send(201, c)
                self._send(404, {})

            def do_PATCH(self):
                u = urlparse(self.path); b = self._body()
                m = re.match(r"^/repos/%s/%s/check-runs/(\d+)$" % (OWNER, REPO), u.path)
                with w.lock:
                    if not m or int(m.group(1)) not in w.checks or self.headers.get("Authorization") != "Bearer gh-installation-token":
                        return self._send(404, {})
                    c = w.checks[int(m.group(1))]
                    if c["name"] in w.refuse_patch:
                        w.refuse_patch.discard(c["name"]); return self._send(422, {"message": "refused"})
                    c.update(b)
                    w.ev(t="check-patch", id=c["id"], name=c["name"], status=c["status"], conclusion=c.get("conclusion"))
                    self._send(200, c)

            def do_GET(self):
                u = urlparse(self.path); q = parse_qs(u.query)
                with w.lock:
                    if self.headers.get("Authorization") != "Bearer gh-installation-token":
                        return self._send(401, {})
                    if u.path == "/repos/%s/%s/pulls/17" % (OWNER, REPO):
                        return self._send(200, {"head": {"sha": w.head}})
                    if re.match(r"^/repos/%s/%s/commits/[0-9a-f]{40}/pulls$" % (OWNER, REPO), u.path):
                        return self._send(200, [{"number": 17}])
                    m = re.match(r"^/repos/%s/%s/commits/([0-9a-f]{40})/check-runs$" % (OWNER, REPO), u.path)
                    if m:
                        runs = [c for c in w.checks.values() if c["head_sha"] == m.group(1) and ("check_name" not in q or c["name"] == q["check_name"][0])]
                        return self._send(200, {"total_count": len(runs) + w.extra_total, "check_runs": runs})
                self._send(404, {})

        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.port = self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def ev(self, **kw):
        with open(self.events, "a") as f:
            f.write(json.dumps(kw) + "\n")

    def events_list(self):
        return [json.loads(l) for l in open(self.events) if l.strip()]

    def close(self):
        self.srv.shutdown()

    def env(self, task_env, **over):
        """The step's env: the rendered entries that hold no Tekton variable, then the test's values."""
        e = dict(os.environ)
        e["PATH"] = os.path.join(self.dir, "bin") + os.pathsep + e["PATH"]
        for x in task_env:
            if "$(" not in str(x.get("value", "$(")):
                e[x["name"]] = str(x["value"])
        e.update(NAMESPACE=NS, GITHUB_API="http://127.0.0.1:%d" % self.port, PROMOTER_TOKEN_URL="http://127.0.0.1:%d/promoter-token" % self.port,
                 API_URL="http://127.0.0.1:%d" % self.port, PROMOTER_TOKEN_FILE=os.path.join(self.dir, "promoter-token"),
                 ORCH_TOKEN_FILE=os.path.join(self.dir, "orch-token"), API_RETRY_SECONDS="0", POLL_SECONDS="0", FAKE_STATE=self.state,
                 FAKE_EVENTS=self.events, FAKE_OUTCOMES=self.outcomes, FAKE_PARENT_UID=PARENT_UID)
        e.update({k: str(v) for k, v in over.items()})
        return e


class Rendered:
    docs = None

    @classmethod
    def load(cls, *extra):
        docs = helm(*extra)
        out = {}
        for n in ("gate-orchestrator-plan", "gate-orchestrator-run-gates", "gate-orchestrator-finalize"):
            out[n] = by_name(docs, "Task", n)
        out["pipeline"] = by_name(docs, "Pipeline", "gate-orchestrator")
        out["docs"] = docs
        return out


def script_of(task, step, tmp, **subs):
    s = [x for x in task["spec"]["steps"] if x["name"] == step][0]
    text = s["script"]
    subs = dict({"step.results.pr-number.path": os.path.join(tmp, "r-pr"), "step.results.superseded.path": os.path.join(tmp, "r-sup")}, **subs)
    for k, v in subs.items():
        text = text.replace("$(%s)" % k, v)
    assert not re.search(r"\$\((results|step|steps|params|context)\.", text), "an unsubstituted Tekton variable is left in the script"
    p = os.path.join(tmp, step + ".sh"); open(p, "w").write(text)
    return p, s.get("env", [])


def table(**over):
    """The classify step's gate table for an image release: every gate runs; over: gate -> 'n/a:<why>' | 'advisory'."""
    names = ["sast", "image-scan", "provenance", "sbom", "values", "itsm", "api-compat", "qa", "policy-validation", "agent-gates", "clearance-gate"]
    t = {n: "run" for n in names}
    t.update({k.replace("_", "-"): v for k, v in over.items()})
    return json.dumps(t)


class OrchestratorTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.r = Rendered.load()
        cls.rp = Rendered.load("--set", "promotion.enabled=true", "--set", "promotion.pinDigest=true")
        cls.gates = json.loads([e for e in [s for s in cls.r["gate-orchestrator-plan"]["spec"]["steps"] if s["name"] == "post"][0]["env"] if e["name"] == "GATES_JSON"][0]["value"])
        cls.names = [g["name"] for g in cls.gates]

    def setUp(self):
        self.w = World()
        self.addCleanup(self.w.close)

    # ---- helpers
    def run_plan(self, r=None, tbl=None, kind="image-release", source="api", head=SHA, pr="17", check=True, **env):
        r = r or self.r
        task = r["gate-orchestrator-plan"]
        out = os.path.join(self.w.dir, "plan.json")
        sp = {}
        res, renv = script_of(task, "resolve", self.w.dir)
        e = self.w.env(renv, REPO_URL=REPO_URL, REVISION=head, PR_NUMBER=pr)
        p = subprocess.run(["bash", res], env=e, capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, p.stderr)
        post, penv = script_of(task, "post", self.w.dir, **{"results.plan.path": out})
        tpath = os.path.join(self.w.dir, "gate-table")  # the classify step's result file, which the post step reads (not an env var)
        open(tpath, "w").write(tbl or table())
        e = self.w.env(penv, REPO_URL=REPO_URL, REVISION=head, PR_NUMBER=open(os.path.join(self.w.dir, "r-pr")).read(), SUPERSEDED=open(os.path.join(self.w.dir, "r-sup")).read(),
                       **dict(dict(PARENT=PARENT, CHANGE_KIND=kind, JUDGED_KIND=kind, CLASS_SOURCE=source, GATE_TABLE_PATH=tpath), **env))
        p = subprocess.run(["bash", post], env=e, capture_output=True, text=True)
        if check:
            self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        return p, (json.load(open(out)) if os.path.exists(out) else None)

    def run_gates(self, plan, r=None, wait=True, **env):
        task = (r or self.r)["gate-orchestrator-run-gates"]
        path, renv = script_of(task, "run-gates", self.w.dir)
        e = self.w.env(renv, **dict(dict(REPO_URL=REPO_URL, REVISION=SHA, PLAN=json.dumps(plan), PARALLELISM="3", PARENT=PARENT, PARENT_UID=PARENT_UID), **env))
        proc = subprocess.Popen(["bash", path], env=e, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if not wait:
            return proc
        out, _ = proc.communicate(timeout=120)
        return proc.returncode, out

    def checks_by_gate(self):
        out = {}
        for c in self.w.checks.values():
            out.setdefault(re.sub(r"^Glidepath / (.*)-$", r"\1", c["name"]), []).append(c)
        return out

    def last(self, gate):
        return self.checks_by_gate()[gate][-1]

    # ---- the Pipeline and its Tasks
    def test_pipeline_names_tokens_and_account_are_what_the_routes_and_the_broker_check(self):
        p = self.r["pipeline"]
        self.assertEqual([t["name"] for t in p["spec"]["tasks"]], ["plan", "run-gates"])
        self.assertEqual([t["name"] for t in p["spec"]["finally"]], ["finalize"])
        refs = {t["name"]: [x["value"] for x in t["taskRef"]["params"] if x["name"] == "name"][0] for t in p["spec"]["tasks"]}
        self.assertEqual(refs, {"plan": "gate-orchestrator-plan", "run-gates": "gate-orchestrator-run-gates"})
        self.assertEqual(p["spec"]["tasks"][1]["runAfter"], ["plan"])
        self.assertNotIn("serviceAccountName", yaml.safe_dump(p), "the account comes from the run (the policy fixes it), never from the Pipeline")
        # the plan task asks the existing classify StepAction once, between resolving and posting
        steps = self.r["gate-orchestrator-plan"]["spec"]["steps"]
        self.assertEqual([s["name"] for s in steps], ["resolve", "classify", "post"])
        self.assertIn("classify-change", yaml.safe_dump(steps[1]["ref"]))
        for t, auds in (("gate-orchestrator-plan", {"glidepath-promoter", "glidepath-gate-orchestrator"}),
                        ("gate-orchestrator-run-gates", {"glidepath-promoter", "glidepath-gate-orchestrator"}), ("gate-orchestrator-finalize", {"glidepath-promoter"})):
            got = {s["serviceAccountToken"]["audience"] for v in self.r[t]["spec"]["volumes"] if "projected" in v for s in v["projected"]["sources"]}
            self.assertEqual(got, auds, t)
        # the plan pod gets no token for the broker's github-installation-token audience: its GitHub fallback never runs
        self.assertNotIn("github-installation-token", yaml.safe_dump(self.r["gate-orchestrator-plan"]["spec"]["volumes"]))

    def test_the_gate_set_is_the_registry_without_external_checks_and_image_promotion(self):
        self.assertEqual(set(self.names), {"sast", "image-scan", "provenance", "sbom", "values", "itsm", "api-compat", "qa", "policy-validation", "agent-gates", "clearance-gate"})
        self.assertEqual(self.names[-1], "clearance-gate", "registry order ends with clearance-gate; run-gates also defers it explicitly")
        guard = helm("--set", "agentGates.clearanceUrl=https://clearance.example", "--set", "agentGates.clearanceChecks=true")
        t = by_name(guard, "Task", "gate-orchestrator-run-gates")
        g = json.loads([e for s in t["spec"]["steps"] for e in s["env"] if e["name"] == "GATES_JSON"][0]["value"])
        self.assertNotIn("agent-gates", [x["name"] for x in g])
        self.assertNotIn("agent-identity", [x["name"] for x in g])

    def test_child_shapes_are_what_the_fanout_templates_pass(self):
        """params, per-task accounts, workspace and timeouts of every gate equal the gitops template's (cannot drift)."""
        for g in self.gates:
            path = os.path.join(TEMPLATES, "pull-request-%s.yaml" % g["name"].replace("agent-gates", "agent-gates"))
            self.assertTrue(os.path.exists(path), path)
            text = re.sub(r"\s*# <IF_[A-Z_]+>", "", open(path).read())
            text = text.replace("<CLEARANCE_REGISTER_TASK>", "register-advisory").replace("<ITSM_GATE_TASK>", "verify-change-advisory")
            d = yaml.safe_load(text)["spec"]
            self.assertEqual(g["pipeline"], [p["value"] for p in d["pipelineRef"]["params"] if p["name"] == "name"][0])
            self.assertEqual(sorted(g["params"]), sorted(p["name"] for p in d["params"]), g["name"])
            self.assertEqual(g["timeouts"], d["timeouts"], g["name"])
            self.assertEqual(g["workspace"], "workspaces" in d, g["name"])
            want = {s["pipelineTaskName"]: s["serviceAccountName"] for s in d.get("taskRunSpecs", [])}
            if g["name"] == "itsm":
                want = {}   # mapped only where the cluster has an itsm provider (the example values have none)
            self.assertEqual(g["accounts"], want, g["name"])
            self.assertEqual(d["taskRunTemplate"]["serviceAccountName"], "pipeline-runner")

    def test_with_an_itsm_provider_and_required_gates_the_accounts_follow_the_onboarding_names(self):
        docs = helm("--set", "itsm.provider=webhook", "--set", "itsm.webhook.url=https://itsm.example", "--set-json", "releaseGuardrailOverrides={\"clearance-gate\":{\"required\":true},\"itsm\":{\"required\":true}}")
        t = by_name(docs, "Task", "gate-orchestrator-run-gates")
        g = {x["name"]: x for x in json.loads([e for s in t["spec"]["steps"] for e in s["env"] if e["name"] == "GATES_JSON"][0]["value"])}
        self.assertEqual(g["itsm"]["accounts"], {"verify-change": "release-record-writer"})
        self.assertEqual(g["clearance-gate"]["accounts"], {"render": "source-runner", "fetch": "clearance-gate", "register": "clearance-gate", "join-release": "release-record-writer"})

    def test_every_catalog_gate_pipeline_the_children_use_exists_and_takes_their_params(self):
        pipes = {d["metadata"]["name"]: d for d in self.r["docs"] if d["kind"] == "Pipeline"}
        for g in self.gates:
            self.assertIn(g["pipeline"], pipes)
            have = {p["name"] for p in pipes[g["pipeline"]]["spec"]["params"]}
            self.assertLessEqual(set(g["params"]), have, g["name"])
            tasks = {t["name"] for t in pipes[g["pipeline"]]["spec"]["tasks"]} | {t["name"] for t in pipes[g["pipeline"]]["spec"].get("finally", [])}
            for task in g["accounts"]:
                self.assertIn(task, tasks, "%s names a task %s does not have" % (g["name"], task))

    # ---- plan
    def test_the_gate_table_is_read_from_the_classify_steps_result_file_not_an_env_substitution(self):
        # Tekton's entrypoint parses a step result that is a JSON object of strings as an object and substitutes its (empty) string value
        # into $(steps.<step>.results.<name>): the gate table arrived empty, the plan fell back to "every gate runs" on every head (GV-1 test 1).
        task = self.r["gate-orchestrator-plan"]
        post = [s for s in task["spec"]["steps"] if s["name"] == "post"][0]
        env = {e["name"]: str(e.get("value", "")) for e in post["env"]}
        self.assertEqual(env["GATE_TABLE_PATH"], "/tekton/steps/step-classify/results/gate-table")
        self.assertNotIn("GATE_TABLE", env)
        self.assertNotIn("results.gate-table)", json.dumps(post))
        self.assertIn("classify", [s["name"] for s in task["spec"]["steps"]])

    def test_a_no_op_pr_is_all_neutral_and_starts_no_child(self):
        tbl = table(**{n: "n/a:kind:no-op" for n in self.names if n not in ("agent-gates",)})
        p, plan = self.run_plan(r=self.rp, tbl=tbl, kind="no-op")
        self.assertEqual(sorted(plan["gates"]), ["agent-gates"])
        for n in self.names:
            if n == "agent-gates":
                self.assertEqual(self.last(n)["status"], "queued")
            else:
                c = self.last(n)
                self.assertEqual((c["status"], c["conclusion"], c["output"]["title"]), ("completed", "neutral", "n/a: no-op"), n)
        ip = self.last("image-promotion")
        self.assertEqual((ip["status"], ip["conclusion"], ip["output"]["title"]), ("completed", "neutral", "n/a: not a release PR"))
        self.assertEqual(sorted(self.w.api_calls[0][2]["notApplicable"]), sorted(n for n in self.names if n != "agent-gates"))
        self.assertEqual(self.w.api_calls[0][2]["changeKind"], "no-op")
        self.assertEqual(len(self.w.api_calls), 1)
        # run-gates with that plan creates exactly agent-gates' child and nothing else
        rc, out = self.run_gates(plan)
        self.assertEqual(rc, 0, out)
        self.assertEqual([e["gate"] for e in self.w.events_list() if e["t"] == "create"], ["agent-gates"])

    def test_with_every_gate_n_a_no_child_run_is_created_at_all(self):
        tbl = table(**{n: "n/a:kind:no-op" for n in self.names})
        p, plan = self.run_plan(r=self.rp, tbl=tbl, kind="no-op")
        self.assertEqual(plan["gates"], {})
        rc, out = self.run_gates(plan)
        self.assertEqual(rc, 0, out)
        self.assertEqual([e for e in self.w.events_list() if e["t"] in ("create", "register", "start")], [])
        self.assertTrue(all(c["conclusion"] == "neutral" for c in self.w.checks.values()))

    def test_image_promotion_is_not_posted_for_an_image_release_or_without_promotion(self):
        self.run_plan(r=self.rp)
        self.assertNotIn("image-promotion", self.checks_by_gate())
        self.setUp()
        self.run_plan(r=self.r, tbl=table(**{n: "n/a:x" for n in self.names}), kind="config")
        self.assertNotIn("image-promotion", self.checks_by_gate())

    def test_image_promotion_is_never_n_a_for_a_change_that_promotes(self):
        # the fan-in's rule (comment-pr-check-result): a rollback promotes, and so does a change judged an image release; no answer proves nothing
        for env in (dict(kind="rollback"), dict(kind="config", JUDGED_KIND="image-release"), dict(kind="config", source="fallback"), dict(kind="config", JUDGED_KIND="")):
            self.setUp()
            self.run_plan(r=self.rp, **env)
            self.assertNotIn("image-promotion", self.checks_by_gate(), env)
        self.setUp()
        self.run_plan(r=self.rp, kind="config")
        self.assertEqual(self.last("image-promotion")["conclusion"], "neutral", "a config change promotes nothing")

    def test_a_retest_with_every_gate_green_asks_again_for_a_promotion_that_is_not(self):
        def retest(kind="image-release", r=None, **promotion):
            self.setUp()
            self.run_plan(r=r or self.rp, kind=kind)
            for c in self.w.checks.values():
                c.update(status="completed", conclusion="success")
            if promotion:
                i = min(self.w.checks) - 1  # not an id the World will hand out
                self.w.checks[i] = dict(next(iter(self.w.checks.values())), id=i, name="Glidepath / image-promotion-", **promotion)
            p, plan = self.run_plan(r=r or self.rp, kind=kind)
            return [g for g, v in plan["gates"].items() if v["a"] != "skip"], p.stdout, plan
        for promotion in ({}, dict(status="completed", conclusion="failure")):
            again, out, plan = retest(**promotion)
            self.assertEqual(again, ["clearance-gate"], (promotion, out))
            self.assertEqual(self.last("clearance-gate")["status"], "queued")
            rc, out = self.run_gates(plan, r=self.rp)
            self.assertEqual(rc, 0, out)
            self.assertEqual([e["gate"] for e in self.w.events_list() if e["t"] == "create"], ["clearance-gate"])
        self.assertEqual(retest(kind="rollback")[0], ["clearance-gate"])
        for promotion in (dict(status="completed", conclusion="success"), dict(status="in_progress", conclusion=None)):
            self.assertEqual(retest(**promotion)[0], [], promotion)
        self.assertEqual(retest(kind="config")[0], [], "nothing to promote")
        self.assertEqual(retest(r=self.r)[0], [], "promotion off")

    def test_image_promotion_n_a_is_posted_once_per_head(self):
        tbl = table(**{n: "n/a:x" for n in self.names})
        self.run_plan(r=self.rp, tbl=tbl, kind="config")
        self.run_plan(r=self.rp, tbl=tbl, kind="config")
        self.assertEqual(len(self.checks_by_gate()["image-promotion"]), 1)

    def test_every_gate_that_runs_gets_one_queued_check_named_exactly_and_the_plan_lists_them(self):
        p, plan = self.run_plan()
        self.assertEqual(sorted(plan["gates"]), sorted(self.names))
        for n in self.names:
            c = self.last(n)
            self.assertEqual((c["name"], c["status"], c["external_id"], c["head_sha"]), ("Glidepath / %s-" % n, "queued", PARENT, SHA))
            self.assertEqual(plan["gates"][n], {"id": c["id"], "a": "run"})
        self.assertEqual([b["notApplicable"] for u, a, b in self.w.api_calls], [[]], "one gate-plan call, to read the ledger: nothing is claimed n/a")
        self.assertEqual(self.w.broker_calls[0][1], {"purpose": "gate-checks"})

    def test_an_advisory_gate_is_planned_as_advisory(self):
        p, plan = self.run_plan(tbl=table(qa="advisory"))
        self.assertEqual(plan["gates"]["qa"]["a"], "advisory")

    def test_a_refused_n_a_claim_is_a_failed_check_never_a_neutral_one(self):
        self.w.plan_verdicts = {"values": ("failure", "classification mismatch")}
        p, plan = self.run_plan(tbl=table(values="n/a:no-values-file", itsm="n/a:x"), kind="config", check=False)
        self.assertNotEqual(p.returncode, 0)
        v = self.last("values")
        self.assertEqual((v["status"], v["conclusion"], v["output"]["title"]), ("completed", "failure", "n/a not accepted"))
        self.assertIn("classification mismatch", v["output"]["summary"])
        self.assertEqual(self.last("itsm")["conclusion"], "neutral")

    def test_when_glidepath_api_cannot_be_asked_every_n_a_gate_fails(self):
        p, plan = self.run_plan(tbl=table(values="n/a:x"), kind="config", check=False, API_URL="http://127.0.0.1:1")
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(self.last("values")["conclusion"], "failure")

    def test_a_missing_or_unparsable_classification_runs_every_gate(self):
        p, plan = self.run_plan(tbl="not json", kind="", source="")
        self.assertEqual(sorted(plan["gates"]), sorted(self.names))
        self.assertEqual([b["notApplicable"] for u, a, b in self.w.api_calls], [[]], "one gate-plan call, to read the ledger: nothing is claimed n/a")

    def test_a_run_for_a_head_that_is_no_longer_the_prs_posts_nothing(self):
        self.w.head = NEWSHA
        p, plan = self.run_plan()
        self.assertTrue(plan["superseded"])
        self.assertEqual(self.w.checks, {})
        rc, out = self.run_gates(plan)
        self.assertEqual(rc, 0, out)
        self.assertEqual([e for e in self.w.events_list() if e["t"] == "create"], [])

    def test_a_retest_skips_the_gates_this_app_already_passed_on_the_head(self):
        self.run_plan()
        for n in ("sast", "sbom"):
            self.w.checks[self.last(n)["id"]].update(status="completed", conclusion="success")
        self.w.checks[self.last("qa")["id"]].update(status="completed", conclusion="failure")
        p, plan = self.run_plan()
        a = {g: v["a"] for g, v in plan["gates"].items()}
        self.assertEqual((a["sast"], a["sbom"], a["qa"], a["image-scan"]), ("skip", "skip", "run", "run"))
        self.assertEqual(a["clearance-gate"], "run")
        s = self.last("sast")
        self.assertEqual((s["status"], s["conclusion"], s["output"]["title"]), ("completed", "success", "Already green on this head"))
        rc, out = self.run_gates(plan)
        self.assertEqual(rc, 0, out)
        created = [e["gate"] for e in self.w.events_list() if e["t"] == "create"]
        self.assertNotIn("sast", created); self.assertNotIn("sbom", created); self.assertIn("qa", created)

    def test_an_older_green_check_under_a_newer_red_one_is_not_a_green_gate(self):
        def end(**red):  # conclude this round's open checks: success, except the gates named
            for g in self.names:
                c = self.last(g)
                if c["status"] != "completed":
                    c.update(status="completed", conclusion=red.get(g.replace("-", "_"), "success"))
        self.run_plan(); end(sbom="failure")                       # round 1: all green except sbom (clearance-gate green too)
        p, plan = self.run_plan()                                  # round 2: sbom and clearance-gate run; clearance-gate ends red
        self.assertEqual(sorted(g for g, v in plan["gates"].items() if v["a"] != "skip"), ["clearance-gate", "sbom"])
        end(clearance_gate="failure")
        p, plan = self.run_plan()                                  # round 3: only the red clearance-gate runs, and its check stays open
        self.assertEqual([g for g, v in plan["gates"].items() if v["a"] != "skip"], ["clearance-gate"])
        self.assertEqual(self.last("clearance-gate")["status"], "queued")
        end()
        p, plan = self.run_plan()                                  # round 4: its newest check is green now, so everything is skipped
        self.assertEqual([g for g, v in plan["gates"].items() if v["a"] != "skip"], [])

    def test_only_a_completed_success_as_the_newest_check_is_a_green_gate(self):
        for status, conclusion in (("in_progress", None), ("completed", "cancelled"), ("completed", "failure")):
            with self.subTest(status=status, conclusion=conclusion):
                self.w.checks.clear()
                self.run_plan(); self.last("sast").update(status="completed", conclusion="success")
                self.run_plan()                                    # posts a newer sast check (a skip); make it what the subtest says
                self.last("sast").update(status=status, conclusion=conclusion)
                p, plan = self.run_plan()
                self.assertEqual(plan["gates"]["sast"]["a"], "run")

    def test_a_skip_whose_check_cannot_be_completed_runs_the_gate(self):
        for refused in ("sast", "clearance-gate"):
            with self.subTest(refused=refused):
                self.w.checks.clear(); self.run_plan(tbl=table(qa="advisory"))
                for c in self.w.checks.values(): c.update(status="completed", conclusion="success")
                self.w.refuse_patch = {"Glidepath / %s-" % refused}
                p, plan = self.run_plan(tbl=table(qa="advisory"))
                # the refused gate runs, and clearance-gate with it (its input changes); the others stay skipped
                self.assertEqual(sorted(g for g, v in plan["gates"].items() if v["a"] != "skip"), sorted({refused, "clearance-gate"}))
                self.assertEqual(plan["gates"][refused]["a"], "run")
                self.assertEqual(self.last(refused)["status"], "queued")
                self.assertEqual(self.last("sbom")["conclusion"], "success")
                rc, out = self.run_gates(plan)
                self.assertEqual(rc, 0, out)
                self.assertEqual((self.last(refused)["status"], self.last(refused)["conclusion"]), ("completed", "success"))
        self.w.checks.clear(); self.run_plan(tbl=table(qa="advisory"))  # an advisory gate goes back to advisory, not to run
        for c in self.w.checks.values(): c.update(status="completed", conclusion="success")
        self.w.refuse_patch = {"Glidepath / qa-"}
        p, plan = self.run_plan(tbl=table(qa="advisory"))
        self.assertEqual(plan["gates"]["qa"]["a"], "advisory")

    def test_a_green_check_the_ledger_does_not_confirm_is_not_a_green_gate(self):
        self.run_plan()
        for c in list(self.w.checks.values()):
            c.update(status="completed", conclusion="success")
        green = {g: "success" for g in self.names}
        for name, ledger in (("no entry", {g: v for g, v in green.items() if g != "sast"}), ("failure", dict(green, sast="failure")), ("n/a", dict(green, sast="n/a"))):
            with self.subTest(name):
                self.w.ledger = ledger
                p, plan = self.run_plan()
                self.assertEqual(sorted(g for g, v in plan["gates"].items() if v["a"] != "skip"), ["clearance-gate", "sast"])
                for c in self.w.checks.values(): c.update(status="completed", conclusion="success")
        self.w.ledger = {}                                          # a pull request without a release record: every gate runs
        p, plan = self.run_plan()
        self.assertEqual([g for g, v in plan["gates"].items() if v["a"] == "skip"], [])

    def test_the_ledger_is_asked_for_also_when_no_gate_is_na_and_without_an_answer_every_gate_runs(self):
        p, plan = self.run_plan()
        self.assertEqual([b["notApplicable"] for u, a, b in self.w.api_calls if u.endswith("/gate-plan")], [[]])
        for c in list(self.w.checks.values()):
            c.update(status="completed", conclusion="success")
        self.w.refuse_plan = True
        p, plan = self.run_plan()                                   # exit 0: nothing was claimed, so nothing is lost but the skip
        self.assertEqual([g for g, v in plan["gates"].items() if v["a"] == "skip"], [])

    def test_a_check_list_longer_than_one_page_is_not_judged(self):
        self.run_plan(); self.last("sast").update(status="completed", conclusion="success")
        self.w.extra_total = 1
        p, plan = self.run_plan()
        self.assertEqual(plan["gates"]["sast"]["a"], "run")

    def test_a_green_check_of_another_app_is_not_a_green_gate(self):
        self.run_plan()
        c = self.last("sast"); c.update(status="completed", conclusion="success", app={"id": 999})
        p, plan = self.run_plan()
        self.assertEqual(plan["gates"]["sast"]["a"], "run")

    def test_clearance_gate_is_skipped_only_when_every_other_gate_is(self):
        self.run_plan()
        for c in list(self.w.checks.values()):
            c.update(status="completed", conclusion="success")
        p, plan = self.run_plan()
        self.assertTrue(all(v["a"] == "skip" for v in plan["gates"].values()), plan)
        rc, out = self.run_gates(plan)
        self.assertEqual(rc, 0, out)
        self.assertEqual([e for e in self.w.events_list() if e["t"] == "create"], [])

    # ---- run-gates
    def test_an_image_release_runs_every_gate_in_the_fixed_order_with_clearance_gate_last(self):
        p, plan = self.run_plan()
        rc, out = self.run_gates(plan)
        self.assertEqual(rc, 0, out)
        ev = self.w.events_list()
        self.assertEqual(sorted(e["gate"] for e in ev if e["t"] == "create"), sorted(self.names))
        for n in self.names:
            seq = [e["t"] for e in ev if e.get("gate") == n and e["t"] in ("create", "register", "start", "complete")]
            self.assertEqual(seq, ["create", "register", "start", "complete"], n)
            create = [e for e in ev if e["t"] == "create" and e["gate"] == n][0]
            self.assertEqual(create["status"], "PipelineRunPending")
            m = create["manifest"]
            self.assertEqual(m["spec"]["taskRunTemplate"], {"serviceAccountName": "pipeline-runner"})
            self.assertEqual(m["metadata"]["ownerReferences"], [{"apiVersion": "tekton.dev/v1", "kind": "PipelineRun", "name": PARENT, "uid": PARENT_UID, "controller": True, "blockOwnerDeletion": False}])
            self.assertFalse([k for k in list(m["metadata"].get("labels", {})) + list(m["metadata"].get("annotations", {})) if k.startswith(("pipelinesascode.tekton.dev/", "glidepath.io/"))])
            self.assertEqual(m["spec"]["pipelineRef"]["params"], [{"name": "kind", "value": "pipeline"}, {"name": "name", "value": n + "-check"}, {"name": "namespace", "value": "platform-catalog"}])
            self.assertEqual({p["name"]: p["value"] for p in m["spec"]["params"]}.get("pr-number"), "17")
        # clearance-gate is created after every other child has ended
        idx = {(e["t"], e["gate"]): i for i, e in enumerate(ev) if "gate" in e}
        for n in self.names:
            if n != "clearance-gate":
                self.assertLess(idx[("complete", n)], idx[("create", "clearance-gate")], n)
        # no more than three children run at once
        running = peak = 0
        for e in ev:
            if e["t"] == "start": running += 1; peak = max(peak, running)
            if e["t"] in ("complete", "cancel"): running -= 1
        self.assertEqual(peak, 3)
        for n in self.names:
            c = self.last(n)
            self.assertEqual((c["status"], c["conclusion"]), ("completed", "success"), n)
        # every check went queued -> in_progress -> completed
        for n in self.names:
            self.assertEqual([e["status"] for e in ev if e["t"] in ("check", "check-patch") and e["name"] == "Glidepath / %s-" % n], ["queued", "in_progress", "completed"], n)

    def test_parallelism_one_runs_one_at_a_time(self):
        p, plan = self.run_plan()
        rc, out = self.run_gates(plan, PARALLELISM="1")
        self.assertEqual(rc, 0, out)
        running = peak = 0
        for e in self.w.events_list():
            if e["t"] == "start": running += 1; peak = max(peak, running)
            if e["t"] in ("complete", "cancel"): running -= 1
        self.assertEqual(peak, 1)

    def test_the_clearance_gate_child_carries_the_fanout_accounts_and_workspace(self):
        p, plan = self.run_plan()
        self.run_gates(plan)
        m = [e for e in self.w.events_list() if e["t"] == "create" and e["gate"] == "clearance-gate"][0]["manifest"]
        self.assertEqual({s["pipelineTaskName"]: s["serviceAccountName"] for s in m["spec"]["taskRunSpecs"]},
                         {"render": "source-runner", "fetch": "clearance-gate", "register-advisory": "clearance-gate", "render-check": "clearance-gate", "join-release": "release-record-writer"})
        self.assertEqual(m["spec"]["workspaces"][0]["name"], "gate")
        self.assertEqual({p["name"]: p["value"] for p in m["spec"]["params"]}, {"repo-url": REPO_URL, "revision": SHA, "app-name": "sample", "pr-number": "17"})
        self.assertNotIn("gate-orchestrator", json.dumps(m))

    def test_a_failing_child_fails_its_check_and_the_others_pass(self):
        open(self.w.outcomes, "w").write(json.dumps({"sbom": "failure", "qa": "timeout"}))
        p, plan = self.run_plan()
        rc, out = self.run_gates(plan)
        self.assertEqual(rc, 0, out)   # a red gate is not an orchestration failure
        self.assertEqual(self.last("sbom")["conclusion"], "failure")
        self.assertEqual(self.last("qa")["conclusion"], "timed_out")
        self.assertEqual(self.last("sast")["conclusion"], "success")
        self.assertEqual(self.last("clearance-gate")["conclusion"], "success")   # started after the red ones too: it judges them

    def test_a_child_that_cannot_be_registered_is_never_started_and_its_check_fails(self):
        self.w.refuse_register = {"sast"}
        p, plan = self.run_plan()
        rc, out = self.run_gates(plan)
        self.assertNotEqual(rc, 0)
        ev = self.w.events_list()
        self.assertEqual([e["t"] for e in ev if e.get("gate") == "sast"], ["create", "cancel"])
        c = self.last("sast")
        self.assertEqual((c["status"], c["conclusion"]), ("completed", "failure"))
        self.assertIn("never started", c["output"]["summary"])
        self.assertEqual(self.last("sbom")["conclusion"], "success")

    def test_a_child_that_cannot_be_created_fails_its_check(self):
        p, plan = self.run_plan()
        rc, out = self.run_gates(plan, FAKE_CREATE_FAILS="sbom")
        self.assertNotEqual(rc, 0)
        c = self.last("sbom")
        self.assertEqual(c["conclusion"], "failure")
        self.assertIn("could not be created", c["output"]["summary"])
        self.assertEqual([e for e in self.w.events_list() if e.get("gate") == "sbom"], [])

    def test_a_child_that_cannot_be_started_is_cancelled_and_its_check_fails(self):
        p, plan = self.run_plan()
        rc, out = self.run_gates(plan, FAKE_START_FAILS="sast")
        self.assertNotEqual(rc, 0)
        self.assertEqual(self.last("sast")["conclusion"], "failure")
        self.assertIn("cancel", [e["t"] for e in self.w.events_list() if e.get("gate") == "sast"])

    def test_a_child_cannot_be_registered_with_the_wrong_token_or_by_a_forged_owner(self):
        # the fake route is GO-1's rule: only a child that exists with that uid and this owner. A forged call is refused, and run-gates reports it.
        p, plan = self.run_plan()
        r = subprocess.run(["curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", "-X", "POST", "http://127.0.0.1:%d/v1/apps/sample/pipelineruns/%s/children" % (self.w.port, PARENT),
                            "-H", "Authorization: Bearer projected-orch-token", "-d", json.dumps({"name": "sast-ghost", "uid": str(uuid.uuid4()), "gate": "sast"})], capture_output=True, text=True)
        self.assertEqual(r.stdout, "403")
        r = subprocess.run(["curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", "-X", "POST", "http://127.0.0.1:%d/v1/apps/sample/pipelineruns/%s/children" % (self.w.port, PARENT),
                            "-H", "Authorization: Bearer the-default-token", "-d", "{}"], capture_output=True, text=True)
        self.assertEqual(r.stdout, "401")

    def test_a_superseded_head_while_running_cancels_the_children_and_the_checks(self):
        p, plan = self.run_plan()
        open(self.w.outcomes, "w").write(json.dumps({n: "hang" for n in self.names}))
        proc = self.run_gates(plan, wait=False, HEAD_CHECK_SECONDS="0", POLL_SECONDS="0.2")
        deadline = time.time() + 30
        while time.time() < deadline and not any(e["t"] == "start" for e in self.w.events_list()):
            time.sleep(0.1)
        self.w.head = NEWSHA
        out, _ = proc.communicate(timeout=60)
        ev = self.w.events_list()
        started = [e["gate"] for e in ev if e["t"] == "start"]
        self.assertTrue(started)
        self.assertEqual(sorted(e["gate"] for e in ev if e["t"] == "cancel"), sorted(started))
        self.assertEqual([e for e in ev if e["t"] == "create" and e["gate"] == "clearance-gate"], [])
        for n in self.names:
            c = self.last(n)
            self.assertEqual((c["status"], c["conclusion"]), ("completed", "cancelled"), n)

    def test_sigterm_cancels_the_children_and_closes_the_checks(self):
        p, plan = self.run_plan()
        open(self.w.outcomes, "w").write(json.dumps({n: "hang" for n in self.names}))
        proc = self.run_gates(plan, wait=False, POLL_SECONDS="0.2")
        deadline = time.time() + 30
        while time.time() < deadline and not any(e["t"] == "start" for e in self.w.events_list()):
            time.sleep(0.1)
        proc.send_signal(signal.SIGTERM)
        out, _ = proc.communicate(timeout=60)
        self.assertEqual(proc.returncode, 143, out)
        for n in self.names:
            self.assertEqual(self.last(n)["conclusion"], "cancelled", n)
        self.assertGreaterEqual(len([e for e in self.w.events_list() if e["t"] == "cancel"]), 1)

    def test_the_budget_ending_times_out_what_is_open(self):
        p, plan = self.run_plan()
        open(self.w.outcomes, "w").write(json.dumps({n: "hang" for n in self.names}))
        rc, out = self.run_gates(plan, RUN_BUDGET_SECONDS="1", POLL_SECONDS="0.3")
        self.assertNotEqual(rc, 0)
        for n in self.names:
            self.assertEqual(self.last(n)["conclusion"], "timed_out", n)

    def test_no_child_is_started_once_the_budget_is_spent(self):
        p, plan = self.run_plan()
        self.w.register_delay = 1.2
        t = time.time()
        rc, out = self.run_gates(plan, RUN_BUDGET_SECONDS="2", PARALLELISM="11")
        self.assertNotEqual(rc, 0)
        created = [e["gate"] for e in self.w.events_list() if e["t"] == "create"]
        self.assertTrue(1 <= len(created) <= 3, created)          # not all ten, which the free slots allowed
        self.assertNotIn("clearance-gate", created)
        self.assertLess(time.time() - t, 30)
        for n in self.names:
            self.assertEqual(self.last(n)["status"], "completed", n)
        self.assertEqual(self.last("clearance-gate")["conclusion"], "timed_out")

    def test_a_registration_does_not_wait_past_the_budget(self):
        p, plan = self.run_plan()
        self.w.register_delay = 20
        t = time.time()
        rc, out = self.run_gates(plan, RUN_BUDGET_SECONDS="2", PARALLELISM="1")
        self.assertNotEqual(rc, 0)
        self.assertLess(time.time() - t, 15)
        ev = [e["t"] for e in self.w.events_list() if e["t"] in ("create", "start", "cancel")]
        self.assertEqual(ev, ["create", "cancel"])
        self.assertEqual({self.last(n)["conclusion"] for n in self.names}, {"timed_out"})   # the registration was cut short: not a gate failure

    def test_a_child_registered_as_the_budget_ends_is_cancelled_not_started(self):
        p, plan = self.run_plan()
        path, env = script_of(self.r["gate-orchestrator-run-gates"], "run-gates", self.w.dir)
        text = open(path).read()
        hook = 'if ! wait="$(budget 30)"; then\n'
        self.assertEqual(text.count(hook), 1)
        self.assertEqual(text.count("--request-timeout=30s"), 0)
        # time passes between the 200 and the start: the same moment a slow client or a paused pod would give
        with open(path, "w") as f:
            f.write(text.replace(hook, "sleep 3\n" + hook))
        e = self.w.env(env, REPO_URL=REPO_URL, REVISION=SHA, PLAN=json.dumps(plan), PARALLELISM="1", PARENT=PARENT, PARENT_UID=PARENT_UID, RUN_BUDGET_SECONDS="2")
        proc = subprocess.run(["bash", path], env=e, capture_output=True, text=True)
        self.assertNotEqual(proc.returncode, 0)
        ev = [x for x in self.w.events_list() if x["t"] in ("create", "start", "cancel")]
        self.assertEqual([x["t"] for x in ev], ["create", "cancel"], proc.stdout + proc.stderr)
        self.assertEqual(self.last(ev[0]["gate"])["conclusion"], "timed_out")

    def test_the_pause_between_registration_tries_ends_with_the_budget(self):
        p, plan = self.run_plan()
        t = time.time()
        rc, out = self.run_gates(plan, RUN_BUDGET_SECONDS="2", PARALLELISM="1", API_URL="http://127.0.0.1:1", API_RETRY_SECONDS="30")
        self.assertNotEqual(rc, 0)
        self.assertLess(time.time() - t, 15)
        self.assertEqual([x for x in self.w.events_list() if x["t"] == "start"], [])

    def test_every_pipeline_timeout_is_written_as_tekton_stores_it(self):
        # Tekton's webhook rewrites a duration ("10m" -> "10m0s"), and Argo CD then shows the Pipeline OutOfSync for ever
        canonical = r"^(([1-9][0-9]*h([0-9]|[1-5][0-9])m|([1-9]|[1-5][0-9])m)?([0-9]|[1-5][0-9])s)$"
        for good in ("10m0s", "1h50m0s", "1h0m0s", "45s"):
            self.assertRegex(good, canonical)
        for bad in ("10m", "1h50m", "60m0s", "1h00m0s", "01s", "90s", "0m5s"):
            self.assertNotRegex(bad, canonical)
        seen = 0
        for d in helm():
            if d["kind"] != "Pipeline":
                continue
            for t in d["spec"].get("tasks", []) + d["spec"].get("finally", []):
                if "timeout" in t:
                    seen += 1
                    self.assertRegex(t["timeout"], canonical, "%s/%s" % (d["metadata"]["name"], t["name"]))
        self.assertGreater(seen, 0)

    def test_run_gates_refuses_a_plan_for_another_commit_or_a_parent_with_another_uid(self):
        p, plan = self.run_plan()
        rc, out = self.run_gates(dict(plan, head=NEWSHA))
        self.assertNotEqual(rc, 0)
        rc, out = self.run_gates(plan, FAKE_PARENT_UID=str(uuid.uuid4()))
        self.assertNotEqual(rc, 0)
        rc, out = self.run_gates(plan, PARALLELISM="0")
        self.assertNotEqual(rc, 0)
        rc, out = self.run_gates(plan, PARENT="sast-abcde")
        self.assertNotEqual(rc, 0)
        self.assertEqual([e for e in self.w.events_list() if e["t"] == "create"], [])

    def test_a_repository_that_is_not_this_apps_gitops_repo_is_refused(self):
        for url in ("https://github.com/o/some-other-repo", "https://github.com/o/gitops-other", "https://example.com/o/gitops-sample", "http://github.com/o/gitops-sample"):
            task = self.r["gate-orchestrator-plan"]
            res, renv = script_of(task, "resolve", self.w.dir)
            p = subprocess.run(["bash", res], env=self.w.env(renv, REPO_URL=url, REVISION=SHA, PR_NUMBER="17"), capture_output=True, text=True)
            self.assertNotEqual(p.returncode, 0, url)
        self.assertEqual(self.w.broker_calls, [], "no token is asked for before the repository is checked")

    # ---- finalize
    def test_finalize_concludes_what_is_open_and_cancels_unfinished_children(self):
        p, plan = self.run_plan()
        done = self.last("sast"); done.update(status="completed", conclusion="success")
        other = self.last("sbom"); other["external_id"] = "gates-other"
        # one child still running
        json.dump({"runs": {"gates-abcde-sbom-xxxxx": {"metadata": {"name": "gates-abcde-sbom-xxxxx", "labels": {"hangar.io/gate": "sbom"}, "uid": "u"},
                                                        "spec": {}, "status": {"conditions": [{"type": "Succeeded", "status": "Unknown"}]}}}}, open(self.w.state, "w"))
        path, env = script_of(self.r["gate-orchestrator-finalize"], "finalize", self.w.dir)
        e = self.w.env(env, REPO_URL=REPO_URL, REVISION=SHA, PR_NUMBER="17", PARENT=PARENT, PIPELINE_STATUS="Failed")
        proc = subprocess.run(["bash", path], env=e, capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(self.last("sast")["conclusion"], "success")                  # already done: untouched
        self.assertEqual(other["status"], "queued")                                   # another run's check: untouched
        for n in self.names:
            if n not in ("sast", "sbom"):
                c = self.last(n)
                self.assertEqual((c["status"], c["conclusion"], c["output"]["title"]), ("completed", "failure", "Not finished"), n)
        self.assertIn("cancel", [e["t"] for e in self.w.events_list()])
        # and for a superseded head: cancelled
        self.setUp(); p, plan = self.run_plan(); self.w.head = NEWSHA
        e = self.w.env(env, REPO_URL=REPO_URL, REVISION=SHA, PR_NUMBER="17", PARENT=PARENT, PIPELINE_STATUS="Failed")
        proc = subprocess.run(["bash", path], env=e, capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertTrue(all(c["conclusion"] == "cancelled" for c in self.w.checks.values()))

    def test_finalize_retries_the_child_cleanup_and_fails_when_it_cannot_do_it(self):
        path, env = script_of(self.r["gate-orchestrator-finalize"], "finalize", self.w.dir)
        kid = {"metadata": {"name": "gates-abcde-sbom-xxxxx", "labels": {"hangar.io/gate": "sbom"}, "uid": "u"}, "spec": {},
               "status": {"conditions": [{"type": "Succeeded", "status": "Unknown"}]}}
        for over, rc, cancelled in (({"FAKE_LIST_FAILS": "2"}, 0, True), ({"FAKE_CANCEL_FAILS": "2"}, 0, True),
                                    ({"FAKE_LIST_FAILS": "9"}, 1, False), ({"FAKE_CANCEL_FAILS": "9"}, 1, False)):
            with self.subTest(over=over):
                self.w.checks.clear(); open(self.w.events, "w").close(); self.run_plan()
                json.dump({"runs": {kid["metadata"]["name"]: kid}}, open(self.w.state, "w"))
                e = self.w.env(env, REPO_URL=REPO_URL, REVISION=SHA, PR_NUMBER="17", PARENT=PARENT, PIPELINE_STATUS="Failed", RETRY_SECONDS="0", FAKE_TICKS="99", **over)
                proc = subprocess.run(["bash", path], env=e, capture_output=True, text=True)
                self.assertEqual(proc.returncode, rc, proc.stdout + proc.stderr)
                self.assertEqual("cancel" in [x["t"] for x in self.w.events_list()], cancelled)
                self.assertTrue(all(c["status"] == "completed" for c in self.w.checks.values()), "the check runs are closed either way")

    def test_finalize_does_nothing_when_everything_ended(self):
        p, plan = self.run_plan()
        self.run_gates(plan)
        n = len([e for e in self.w.events_list() if e["t"] == "check-patch"])
        path, env = script_of(self.r["gate-orchestrator-finalize"], "finalize", self.w.dir)
        e = self.w.env(env, REPO_URL=REPO_URL, REVISION=SHA, PR_NUMBER="17", PARENT=PARENT, PIPELINE_STATUS="Succeeded")
        self.assertEqual(subprocess.run(["bash", path], env=e, capture_output=True, text=True).returncode, 0)
        self.assertEqual(len([e for e in self.w.events_list() if e["t"] == "check-patch"]), n)

    def test_finalize_leaves_the_gates_runs_own_check_to_pipelines_as_code(self):
        # Pipelines-as-Code gives the check run of the gates- run the run's name as external id too, and it is still in progress while finalize runs.
        p, plan = self.run_plan()
        own = dict(next(iter(self.w.checks.values())), id=min(self.w.checks) - 1, name="Glidepath / gates-", status="in_progress", external_id=PARENT)
        own.pop("conclusion", None)
        self.w.checks[own["id"]] = own
        self.last("sast").update(status="completed", conclusion="success")
        self.last("sbom").update(status="in_progress")                                # a child gate left unfinished
        path, env = script_of(self.r["gate-orchestrator-finalize"], "finalize", self.w.dir)
        e = self.w.env(env, REPO_URL=REPO_URL, REVISION=SHA, PR_NUMBER="17", PARENT=PARENT, PIPELINE_STATUS="Failed")
        proc = subprocess.run(["bash", path], env=e, capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual((own["status"], own.get("conclusion")), ("in_progress", None))
        self.assertEqual((self.last("sbom")["status"], self.last("sbom")["conclusion"]), ("completed", "failure"))
        self.assertEqual([c["name"] for c in self.w.checks.values() if c["status"] != "completed"], ["Glidepath / gates-"], "every gate's check is closed")

    def test_no_token_is_ever_printed(self):
        p, plan = self.run_plan()
        rc, out = self.run_gates(plan)
        for t in ("gh-installation-token", "projected-orch-token", "projected-promoter-token"):
            self.assertNotIn(t, out + p.stdout + p.stderr)


if __name__ == "__main__":
    unittest.main()
