#!/usr/bin/env python3
"""SEC-10: agentGates.clearanceCAConfigMap makes the catalog trust a named CA for Clearance's URL.

Unset: no Task mounts it and no Clearance curl call carries --cacert. Set: exactly the Tasks whose steps call
agentGates.clearanceUrl mount the ConfigMap read-only and pass the file to those curl calls, and no other Task does.
Then one rendered Clearance curl call runs against an https server with a throwaway CA: it succeeds only with the file.

Needs helm, openssl, curl and pyyaml.
Run:  python3 charts/glidepath-catalog/tests/clearance_ca_test.py
"""
import http.server
import os
import re
import shlex
import ssl
import subprocess
import tempfile
import threading
import unittest

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
CATALOG = os.path.join(ROOT, "charts", "glidepath-catalog")
EXAMPLE = os.path.join(CATALOG, "tests", "values.example.yaml")
CA_DIR = "/var/run/clearance-ca"
# The Tasks that call Clearance with curl, and the steps in them that do.
CLEARANCE_STEPS = {
    "clearance-gate": {"register"},
    "clearance-gate-fetch": {"fetch"},
    "agent-gates": {"verify"},
    "agent-definitions": {"review"},
    "agent-release": {"release"},
}


def render(*args):
    r = subprocess.run(["helm", "template", "c", CATALOG, "-f", EXAMPLE, *args], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return [d for d in yaml.safe_load_all(r.stdout) if d and d.get("kind") in ("Task", "StepAction")]


def steps(doc):
    return doc["spec"].get("steps", []) if doc["kind"] == "Task" else [doc["spec"]]


def mounts(step):
    return [m for m in step.get("volumeMounts") or [] if m["name"] == "clearance-ca"]


def script_and_env(step):
    return step.get("script", "") + "\n".join(str(e.get("value", "")) for e in step.get("env") or [])


class ClearanceCA(unittest.TestCase):
    def test_unset_renders_no_trace(self):
        for doc in render("--set", "agentGates.clearanceUrl=https://clearance.example"):
            self.assertNotIn("clearance-ca", [v["name"] for v in doc["spec"].get("volumes") or []], doc["metadata"]["name"])
            for s in steps(doc):
                self.assertEqual(mounts(s), [])
                self.assertNotIn("--cacert", script_and_env(s), doc["metadata"]["name"])

    def test_set_mounts_exactly_the_clearance_callers(self):
        docs = render("--set", "agentGates.clearanceUrl=https://clearance.example",
                      "--set", "agentGates.clearanceCAConfigMap=trust-bundle", "--set", "agentGates.clearanceCAKey=bundle.pem")
        got = {}
        for doc in docs:
            name = doc["metadata"]["name"]
            vols = [v for v in doc["spec"].get("volumes") or [] if v["name"] == "clearance-ca"]
            ms = {s["name"] for s in steps(doc) if mounts(s)}
            if vols or ms:
                got[name] = ms
                self.assertEqual(len(vols), 1, name)
                self.assertEqual(vols[0]["configMap"]["name"], "trust-bundle")
                self.assertEqual(vols[0]["configMap"]["items"], [{"key": "bundle.pem", "path": "bundle.pem"}])
                for s in steps(doc):
                    for m in mounts(s):
                        self.assertEqual((m["mountPath"], m["readOnly"]), (CA_DIR, True))
        self.assertEqual(got, CLEARANCE_STEPS)

    def test_every_clearance_curl_has_the_file_and_no_other_does(self):
        docs = render("--set", "agentGates.clearanceUrl=https://clearance.example",
                      "--set", "agentGates.clearanceCAConfigMap=trust-bundle")
        flag = '--cacert "%s/ca.crt"' % CA_DIR
        for doc in docs:
            name = doc["metadata"]["name"]
            for s in steps(doc):
                text = script_and_env(s)
                has = "--cacert" in text
                want = s.get("name") in CLEARANCE_STEPS.get(name, set())
                self.assertEqual(has, want, "%s/%s" % (name, s.get("name")))
                if not want:
                    continue
                # each curl that posts to a Clearance path carries the flag; GitHub calls do not
                calls = [c for c in re.findall(r"curl [^\n]*", text.replace("\\\n", " ")) if "CLEARANCE_URL" in c]
                self.assertGreater(len(calls), 0, name)
                for c in calls:
                    self.assertIn(flag, c, "%s: a Clearance curl call without the CA" % name)
                for line in text.splitlines():
                    if "api.github.com" in line and "curl" in line:
                        self.assertNotIn("--cacert", line)
        # the lib that rides in clearance-gate-fetch's environment: only its Clearance call changes
        fetch = next(d for d in docs if d["metadata"]["name"] == "clearance-gate-fetch")
        lib = next(e["value"] for s in steps(fetch) for e in s.get("env") or [] if e["name"] == "RELEASE_SOURCE_LIB")
        self.assertEqual(lib.count("--cacert"), 1)
        self.assertRegex(lib.replace("\\\n", " "), r"curl --cacert \"[^\"]+\" [^\n]*/v1/provenance")

    def test_curl_trusts_the_ca_only_with_the_file(self):
        docs = render("--set", "agentGates.clearanceUrl=https://clearance.example",
                      "--set", "agentGates.clearanceCAConfigMap=trust-bundle")
        reg = next(s for d in docs if d["metadata"]["name"] == "clearance-gate" for s in steps(d) if s["name"] == "register")
        m = re.search(r"curl (--cacert \"[^\"]+\") (--silent --show-error --max-time 30 --retry 2 --retry-connrefused)", reg["script"])
        self.assertIsNotNone(m)
        with tempfile.TemporaryDirectory() as d:
            def sh(*a):
                subprocess.run(a, cwd=d, check=True, capture_output=True)
            sh("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "ca.key", "-out", "ca.crt",
               "-subj", "/CN=test-ca", "-days", "2", "-addext", "basicConstraints=critical,CA:TRUE")
            sh("openssl", "req", "-newkey", "rsa:2048", "-nodes", "-keyout", "srv.key", "-out", "srv.csr", "-subj", "/CN=localhost")
            with open(os.path.join(d, "ext.cnf"), "w") as f:
                f.write("subjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=CA:FALSE\n")
            sh("openssl", "x509", "-req", "-in", "srv.csr", "-CA", "ca.crt", "-CAkey", "ca.key", "-CAcreateserial",
               "-out", "srv.crt", "-days", "2", "-extfile", "ext.cnf")

            class H(http.server.BaseHTTPRequestHandler):
                def do_POST(self):
                    self.rfile.read(int(self.headers.get("Content-Length", 0)))
                    self.send_response(200)
                    self.send_header("Content-Length", "2")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(b"{}")
                    self.wfile.flush()

                def log_message(self, *a):
                    pass

            srv = http.server.HTTPServer(("127.0.0.1", 0), H)
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(os.path.join(d, "srv.crt"), os.path.join(d, "srv.key"))
            srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            url = "https://localhost:%d/v1/clearances" % srv.server_address[1]
            flags = shlex.split(m.group(2))
            try:
                # the rendered flag, its path swapped for the test CA file
                with_ca = ["curl", "--cacert", os.path.join(d, "ca.crt"), *flags, "-X", "POST", "--data", "{}", url]
                without = ["curl", *flags, "-X", "POST", "--data", "{}", url]
                ok = subprocess.run(with_ca, capture_output=True, text=True)
                self.assertEqual((ok.returncode, ok.stdout), (0, "{}"), ok.stderr)
                bad = subprocess.run(without, capture_output=True, text=True)
                self.assertNotEqual(bad.returncode, 0)
                self.assertEqual(bad.returncode, 60, bad.stderr)  # CURLE_PEER_FAILED_VERIFICATION
            finally:
                srv.shutdown()


if __name__ == "__main__":
    unittest.main()
