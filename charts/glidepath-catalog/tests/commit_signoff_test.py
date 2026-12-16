#!/usr/bin/env python3
"""Every commit the platform makes that can land in a pull request or on a branch carries a Signed-off-by trailer (the dco check).

The dco workflow (.github/workflows/dco.yml) wants a `Signed-off-by: Name <email>` line on every commit that is not a GitHub-made merge or a
GitHub-signed bot commit. Bot commits made with `git commit` therefore need `-s` / `--signoff` (the trailer is the configured user.name and
user.email, which is also the commit's author). This scans, with no fixed list:

  scripts    every `git commit` in every rendered Task, StepAction and Pipeline of this chart, in .github/workflows, and in the shell and
             Python files under catalog/ and hack/ (tests excluded) must pass -s/--signoff, and the script must set user.name and user.email
             before it (a commit with no identity set fails, or signs off as whoever the runner is);
  api        every POST to /git/commits (the Git Data API) must send no author and no committer: GitHub then makes the App's bot the author,
             signs it and makes web-flow the committer, which dco exempts. A custom author or committer would drop the signature and the
             exemption and the commit would need its own trailer.

Needs helm, pyyaml.   Run:  python3 charts/glidepath-catalog/tests/commit_signoff_test.py
"""
import glob
import os
import re
import subprocess
import unittest

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
CATALOG = os.path.join(ROOT, "charts", "glidepath-catalog")

GIT_COMMIT = re.compile(r"(?<![\w-])git\s+(?:-c\s+\S+\s+|-C\s+\S+\s+)*commit\b([^\n]*)")
SIGNOFF = re.compile(r"(?:^|\s)(?:--signoff|-[A-Za-z]*s[A-Za-z]*)(?=\s|$)")
QUOTED = re.compile(r'"[^"\n]*"|\'[^\'\n]*\'')


def logical(text):
    return re.sub(r"\\\n\s*", " ", text)


def commit_sites(text):
    """(command line after `git commit`, text before it) for each git commit that is code, not a comment."""
    text = logical(text)
    for m in GIT_COMMIT.finditer(text):
        line_start = text.rfind("\n", 0, m.start()) + 1
        if text[line_start:m.start()].lstrip().startswith("#"):
            continue
        yield m.group(1), text[:m.start()]


def has_signoff(args):
    return bool(SIGNOFF.search(QUOTED.sub(" ", args)))


def resource_scripts(d):
    """(label, script) of every step in one rendered resource. A StepAction has its script in spec.script, not in a step list."""
    name = f"{d['kind']}/{d['metadata']['name']}"
    spec = d.get("spec") or {}
    out = [(name, spec["script"])] if d["kind"] == "StepAction" and spec.get("script") else []
    steps = list(spec.get("steps") or [])
    for t in (spec.get("tasks") or []) + (spec.get("finally") or []):
        steps += (t.get("taskSpec") or {}).get("steps") or []
    return out + [(f"{name} step {s.get('name')}", s["script"]) for s in steps if s.get("script")]


def commit_bodies(text):
    """The whole object around each `parents:` key, plus the rest of the lines it starts and ends on (`{...} + {author: ...}`)."""
    text = logical(text)
    for m in re.finditer(r"\bparents[\"']?\s*:", text):
        start, depth = m.start(), 0
        while start > 0:
            start -= 1
            if text[start] == "}":
                depth += 1
            elif text[start] == "{":
                if depth == 0:
                    break
                depth -= 1
        end, depth = m.end(), 0
        while end < len(text):
            if text[end] == "{":
                depth += 1
            elif text[end] == "}":
                if depth == 0:
                    break
                depth -= 1
            end += 1
        stop = text.find("\n", end)
        yield text[text.rfind("\n", 0, start) + 1:stop if stop >= 0 else len(text)]


def sets_identity(body):
    return bool(re.search(r"\b(author|committer)\b", body))


def scripts():
    """(label, text) of everything that can run git."""
    out = []
    r = subprocess.run(["helm", "template", "c", CATALOG, "-f", os.path.join(CATALOG, "tests", "values.example.yaml")], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    for d in yaml.safe_load_all(r.stdout):
        if d:
            out += resource_scripts(d)
    for pat in (".github/workflows/*.y*ml", "catalog/**/*.sh", "catalog/**/*.py", "hack/**/*.sh", "hack/**/*.py"):
        for p in glob.glob(os.path.join(ROOT, pat), recursive=True):
            rel = os.path.relpath(p, ROOT)
            if re.search(r"(^|/)(tests?|fixtures)/|_test\.|/test_", rel) or rel.endswith("dco.yml"):
                continue
            out.append((rel, open(p, encoding="utf-8").read()))
    return out


SCRIPTS = scripts()


class CommitSignoff(unittest.TestCase):
    def test_the_scan_finds_the_commit_steps(self):
        n = sum(len(list(commit_sites(t))) for _, t in SCRIPTS)
        self.assertGreaterEqual(n, 9, "the scan found fewer git commit steps than the platform has: the pattern no longer matches")

    def test_every_git_commit_signs_off(self):
        bad = [f"{label}: git commit{args.rstrip()[:70]}" for label, text in SCRIPTS for args, _ in commit_sites(text) if not has_signoff(args)]
        self.assertEqual(bad, [], "git commit without -s/--signoff (the dco check fails on the pull request):\n  " + "\n  ".join(bad))

    def test_identity_is_set_before_every_commit(self):
        bad = []
        for label, text in SCRIPTS:
            for args, before in commit_sites(text):
                if not (re.search(r"user\.name", before) and re.search(r"user\.email", before)):
                    bad.append(f"{label}: git commit{args.rstrip()[:50]}")
        self.assertEqual(bad, [], "a commit before user.name and user.email are configured in the same script:\n  " + "\n  ".join(bad))

    def test_api_commits_carry_no_author_or_committer(self):
        bad, seen = [], 0
        for label, text in SCRIPTS:
            if not re.search(r"/git/commits[\"'\s]", text) or not re.search(r"\bPOST\b", text):
                continue
            bodies = list(commit_bodies(text))
            seen += len(bodies)
            bad += [f"{label}: {b.strip()[:90]}" for b in bodies if sets_identity(b)]
        self.assertGreater(seen, 0, "no Git Data API commit body found: the scan no longer matches")
        self.assertEqual(bad, [], "an API commit with its own author/committer is neither GitHub-signed nor signed off:\n  " + "\n  ".join(bad))

    def test_a_stepaction_script_is_scanned(self):
        found = resource_scripts({"kind": "StepAction", "metadata": {"name": "x"}, "spec": {"script": "git commit -m x\n"}})
        self.assertEqual([has_signoff(args) for _, text in found for args, _ in commit_sites(text)], [False])

    def test_the_whole_api_commit_body_is_read(self):
        body = "jq -n '{\n  message: $m,\n%s  tree: $t,\n  parents: [$p]%s\n}'\necho author\n"
        self.assertEqual([sets_identity(b) for b in commit_bodies(body % ("", ""))], [False])
        for field in ("author", "committer"):
            with self.subTest(field):
                self.assertEqual([sets_identity(b) for b in commit_bodies(body % (f"  {field}: {{name: $n}},\n", ""))], [True])
                self.assertEqual([sets_identity(b) for b in commit_bodies(body % ("", f",\n  {field}: {{name: $n}}"))], [True])


if __name__ == "__main__":
    unittest.main()
