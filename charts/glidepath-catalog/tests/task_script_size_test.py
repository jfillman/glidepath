#!/usr/bin/env python3
"""No catalog Task's step scripts may come near the size Tekton can hand to a pod.

Tekton's place-scripts init container gets every script of a Task's pod (each step's, StepAction steps included, and each sidecar's)
in ONE argument (`sh -c <text>`): per script a few lines of shell around the script, base64-encoded. Linux caps a single argument at
MAX_ARG_STRLEN = 32 pages = 131072 bytes (4 KiB pages; the lab's arm64 node has 4096-byte pages too). Past that every pod of the Task
fails with "exec /bin/sh: argument list too long" before any step runs.

It happened twice to clearance-gate:
  - glidepath#247 inlined files/lib/release-source.sh into its fetch step: 138044 bytes (gitops-parachute#14).
  - CG-3 (3277dc5) added the classify step, a StepAction resolved into the Task at run time. This test then read only the Task's own
    `script:` fields, never saw the StepAction's ~11 KB, and passed while the live argument was 131559 bytes on eks-dev (2026-11-26).
    The Task was split in two (clearance-gate-fetch, clearance-gate), and this test now inlines every StepAction a step refers to.

The estimate per script is what Tekton (pkg/pod/script.go) does: a script without a shebang gets the default preamble
("#!/bin/sh\nset -e\n"), the result is base64-encoded, and PER_SCRIPT_OVERHEAD covers the heredoc and decode-script lines around it
(measured: 6 steps, 138044 live vs 136944 of base64; the 2026-11-26 failure, 7 steps, estimates within 1% of its 131559). Tekton also
substitutes $(params.*), $(results.*.path) and the like into a script first; that changes a few bytes, not kilobytes.

Every Task, rendered with the largest realistic values, must stay under LIMIT = 75% of the cap: the headroom is for values a
cluster sets that the renders here do not (longer lists, hosts) and for the next feature. Library text a step needs belongs in the
toolbox image ($PLATFORM_LIB) or in a step env var (as RELEASE_SOURCE_LIB and PROTECTION_LIB do), not in the script; a Task that still
does not fit is split into two Tasks that hand each other data on the run's workspace (clearance-gate-fetch / clearance-gate).

Run:  python3 charts/glidepath-catalog/tests/task_script_size_test.py   (needs helm, pyyaml; -v prints the largest Tasks)
"""
import base64
import os
import re
import subprocess
import sys
import unittest

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
CATALOG = os.path.join(ROOT, "charts", "glidepath-catalog")
VALUES = os.path.join(CATALOG, "tests", "values.example.yaml")
HARD_CAP = 131072  # MAX_ARG_STRLEN: 32 * 4096
LIMIT = HARD_CAP * 75 // 100  # 98304
PER_SCRIPT_OVERHEAD = 200  # place-scripts' own text around each script
DEFAULT_PREAMBLE = "#!/bin/sh\nset -e\n"  # Tekton's, for a script with no shebang

# The renders that add the most script text: the example values, and the same with every optional feature on (what a lab turns on).
RENDERS = {
    "example values": [],
    "promotion on": [
        "--set", "promotion.enabled=true", "--set", "promotion.pinDigest=true",
        "--set", "registries.flight.namespace=riley-roooo", "--set", "promotion.promoter.repo=riley-roooo/flight-promoter",
        "--set-json", 'releaseGuardrailOverridesByApp={"backstage":{"image-scan":{"required":false}}}',
    ],
    "itsm on": ["--set", "itsm.provider=webhook"],
}


def render_text(extra):
    return subprocess.run(["helm", "template", "t", CATALOG, "-f", VALUES, "--namespace", "platform-catalog", *extra],
                          capture_output=True, text=True, check=True).stdout


def split_docs(text):
    """[(template path under templates/, document)] of helm's output: helm puts `# Source: <chart>/templates/<path>` above each document."""
    out = []
    for chunk in re.split(r"^---\s*$", text, flags=re.M):
        m = re.search(r"^# Source: [^/]+/templates/(\S+)\s*$", chunk, re.M)
        doc = yaml.safe_load(chunk)
        if doc:
            out.append((m.group(1) if m else None, doc))
    return out


def render(extra):
    return [d for _, d in split_docs(render_text(extra))]


KIND_TASK = re.compile(r"""^kind:[ \t]*(["']?)Task\1[ \t]*(#.*)?$""", re.M)
NAME_LINE = re.compile(r"""^  name:[ \t]*(?:"([^"]*)"|'([^']*)'|([^\s#"'][^\s#]*))[ \t]*(#.*)?$""", re.M)


ANY_KIND = re.compile(r"""^["']?kind["']?:[ \t]*(?:"([^"]*)"|'([^']*)'|([^\s#"']+))[ \t]*(#.*)?$""", re.M)
CONTROL_LINE = re.compile(r"^[ \t]*\{\{.*\}\}[ \t]*$")
BRANCH_LINE = re.compile(r"^[ \t]*\{\{-?[ \t]*(?:if|else|end)\b.*\}\}[ \t]*$", re.M)


def _segment_tasks(seg, rel):
    """[Task names] of one single-resource piece of a template (control lines dropped). Raises when it cannot tell what the piece is."""
    plain = "\n".join(l for l in seg.split("\n") if not CONTROL_LINE.match(l))
    if not [l for l in plain.split("\n") if l.strip() and not l.lstrip().startswith("#")]:
        return []
    kinds = [next(g for g in m.groups()[:3] if g is not None) for m in ANY_KIND.finditer(plain)]
    if len(kinds) > 1:
        raise AssertionError(f"{rel}: more than one top-level kind ({kinds}) in one piece of a template: this scan cannot tell which resource is which")
    try:
        doc = yaml.safe_load(plain)
    except yaml.YAMLError:
        doc = None
    if isinstance(doc, dict) and "kind" in doc:
        kind, name = doc["kind"], (doc.get("metadata") or {}).get("name")
    elif kinds:  # does not parse as plain YAML (a `{{ }}` inside a value): the line reader
        kind = kinds[0]
        meta = re.search(r"^metadata:[ \t]*(#.*)?\n((?:[ \t]+.*\n|[ \t]*\n)*)", plain + "\n", re.M)
        m = NAME_LINE.search(meta.group(2)) if meta else None
        name = next((g for g in m.groups()[:3] if g), None) if m else None
    else:
        raise AssertionError(f"{rel}: a piece of a template that is neither parseable YAML nor has a readable top-level kind: it is not assumed to be a non-Task")
    if kind != "Task":
        return []
    if not isinstance(name, str) or not name or "{{" in name:
        raise AssertionError(f"{rel}: a `kind: Task` document whose metadata.name this scan cannot read literally "
                             f"({name or 'no metadata.name'}): the size guard cannot tell which Task it is")
    return [name]


def task_names(chunk, rel="<template>"):
    """The Task names a template document declares. A document that picks between resources with if/else (two top-level kinds) is read
    one branch at a time, so a Task is not hidden by the other branch's kind. Whatever cannot be classified raises."""
    if len(ANY_KIND.findall(chunk)) > 1:
        names = []
        for seg in BRANCH_LINE.split(chunk):
            names += _segment_tasks(seg, rel)
        return names
    return _segment_tasks(chunk, rel)


def declared_tasks(templates_dir):
    """[(Task name, template path under templates_dir)] for every `kind: Task` document in the templates, whatever order the mapping's
    keys come in. A Task document whose name this scan cannot read (a templated name, no metadata.name) raises: a Task the guard
    cannot identify must fail the test, not drop out of it."""
    declared = []
    for dirpath, _, files in os.walk(templates_dir):
        for f in sorted(files):
            if not f.endswith((".yaml", ".yml")):
                continue  # _helpers.tpl and the like hold no resources
            path = os.path.join(dirpath, f)
            rel = os.path.relpath(path, templates_dir)
            with open(path) as fh:
                text = fh.read()
            for chunk in re.split(r"^---\s*$", text, flags=re.M):
                for n in task_names(chunk, rel):
                    if (n, rel) in declared:
                        raise AssertionError(f"{rel}: declares the Task {n} more than once (two if/else branches?): one render would "
                                             "satisfy both declarations, so the second is never measured separately")
                    declared.append((n, rel))
    return declared


def rendered_task_sources():
    """{(Task name, template path)} over every render in RENDERS."""
    out = set()
    for extra in RENDERS.values():
        out |= {(d["metadata"]["name"], src) for src, d in split_docs(render_text(extra)) if d.get("kind") == "Task"}
    return out


def unmeasured(declared, rendered_sources):
    """The declarations no render produced: (name, template) pairs, so a template that reuses a measured Task's name still counts."""
    return sorted(set(declared) - set(rendered_sources))


def ref_name(ref):
    """The StepAction a step's `ref` names: a local ref (name) or a resolver ref (the cluster resolver's `name` param)."""
    if ref.get("name"):
        return ref["name"]
    names = [p["value"] for p in ref.get("params", []) if p["name"] == "name"]
    kinds = [p["value"] for p in ref.get("params", []) if p["name"] == "kind"]
    assert names and kinds == ["stepaction"], f"a step ref this test cannot resolve: {ref}"
    return names[0]


def script_bytes(script):
    """One script's share of the place-scripts argument, as Tekton builds it."""
    if not script:
        return 0
    if not script.startswith("#!"):
        script = DEFAULT_PREAMBLE + script
    return len(base64.b64encode(script.encode())) + PER_SCRIPT_OVERHEAD


def scripts_of(task, stepactions):
    """[(step name, script)] of the Task's pod: its steps (a StepAction step's script inlined, as Tekton resolves it) and sidecars."""
    out = []
    spec = task["spec"]
    for s in spec.get("steps", []):
        if "ref" in s:
            name = ref_name(s["ref"])
            assert name in stepactions, f"{task['metadata']['name']}/{s['name']}: StepAction {name} is not in the catalog render"
            out.append((s["name"] + " (StepAction " + name + ")", stepactions[name]["spec"].get("script", "")))
        else:
            out.append((s["name"], s.get("script", "")))
    for s in spec.get("sidecars", []):
        out.append(("sidecar " + s["name"], s.get("script", "")))
    return out


def estimates(docs):
    """{Task name: (total estimated bytes, [(step, bytes)])}."""
    stepactions = {d["metadata"]["name"]: d for d in docs if d.get("kind") == "StepAction"}
    sizes = {}
    for d in docs:
        if d.get("kind") == "Task":
            parts = [(n, script_bytes(s)) for n, s in scripts_of(d, stepactions)]
            sizes[d["metadata"]["name"]] = (sum(b for _, b in parts), parts)
    return sizes


def report(sizes, n=8):
    lines = []
    for name, (total, parts) in sorted(sizes.items(), key=lambda kv: -kv[1][0])[:n]:
        lines.append(f"{name:28s} {total:7d}  {100 * total / HARD_CAP:5.1f}% of {HARD_CAP}  " + ", ".join(f"{s} {b}" for s, b in parts))
    return "\n".join(lines)


class TaskScriptSize(unittest.TestCase):
    def test_every_task_fits(self):
        self.assertLess(LIMIT, HARD_CAP)
        for label, extra in RENDERS.items():
            docs = render(extra)
            sizes = estimates(docs)
            self.assertGreater(len(sizes), 10, "rendered too few Tasks: the guard is looking at nothing")
            self.assertIn("clearance-gate", sizes)
            self.assertIn("clearance-gate-fetch", sizes)
            if "-v" in sys.argv or os.environ.get("VERBOSE"):
                print(f"\n[{label}] estimated place-scripts argument, largest Tasks (limit {LIMIT}):\n" + report(sizes))
            over = {n: s for n, (s, _) in sizes.items() if s > LIMIT}
            self.assertFalse(over, f"{label}: Task scripts over {LIMIT} estimated place-scripts bytes (75% of the {HARD_CAP} Linux caps one "
                                   f"argument at):\n{report({n: sizes[n] for n in over}, n=len(over))}")

    def test_every_task_template_is_measured(self):
        # AW-4: a Task template none of RENDERS produces (behind a flag nobody turns on) would escape the size guard. Every
        # `kind: Task` in templates/ must be rendered, matched by the template it came from and not only by Task name: a
        # replacement template that reuses a measured Task's name is still unmeasured.
        declared = declared_tasks(os.path.join(CATALOG, "templates"))
        self.assertGreater(len(declared), 10, "found too few Task templates: the scan is looking at nothing")
        missing = unmeasured(declared, rendered_task_sources())
        self.assertFalse(missing, f"Task templates no render in RENDERS produces, so the size guard never measures them "
                                  f"(add a render that turns them on): {missing}")

    def _scan(self, files):
        """declared_tasks over a throwaway templates directory holding {relative path: text}."""
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            for rel, text in files.items():
                os.makedirs(os.path.dirname(os.path.join(tmp, rel)), exist_ok=True)
                with open(os.path.join(tmp, rel), "w") as f:
                    f.write(text)
            return declared_tasks(tmp)

    def test_a_new_task_template_outside_the_renders_fails(self):
        # Negative (AW-4): a new Task template behind a flag no render sets, next to the real templates, is reported.
        new = "{{- if .Values.nobodySetsThis }}\napiVersion: tekton.dev/v1\nkind: Task\nmetadata:\n  name: brand-new-task\nspec:\n  steps: []\n{{- end }}\n"
        declared = declared_tasks(os.path.join(CATALOG, "templates")) + self._scan({"tasks/brand-new-task.yaml": new})
        self.assertIn(("brand-new-task", "tasks/brand-new-task.yaml"), unmeasured(declared, rendered_task_sources()))

    def test_discovery_does_not_depend_on_key_order(self):
        # metadata before kind is as valid as kind before metadata (CodeRabbit, glidepath#311)
        text = "apiVersion: tekton.dev/v1\nmetadata:\n  labels: {a: b}\n  name: reordered\nkind: Task\nspec:\n  steps: []\n"
        self.assertEqual(self._scan({"tasks/r.yaml": text}), [("reordered", "tasks/r.yaml")])

    def test_two_templates_with_one_task_name_are_both_counted(self):
        # A replacement template (flag off) declaring a name a rendered template also has must not be satisfied by that rendered one.
        doc = "kind: Task\nmetadata:\n  name: clearance-gate\n"
        declared = self._scan({"tasks/a.yaml": doc, "tasks/b.yaml": doc})
        self.assertEqual(sorted(declared), [("clearance-gate", "tasks/a.yaml"), ("clearance-gate", "tasks/b.yaml")])
        self.assertEqual(unmeasured(declared, {("clearance-gate", "tasks/a.yaml")}), [("clearance-gate", "tasks/b.yaml")])

    def test_comments_and_quotes_do_not_hide_a_task(self):
        # CodeRabbit, glidepath#311 (second review): `kind: Task # note`, `kind: "Task"` and a quoted name.
        for kind, name in (("Task # why", "t1"), ('"Task"', '"t1"'), ("'Task'", "'t1' # c")):
            text = f"apiVersion: tekton.dev/v1\nkind: {kind}\nmetadata:\n  name: {name}\nspec:\n  steps: []\n"
            self.assertEqual(self._scan({"tasks/q.yaml": text}), [("t1", "tasks/q.yaml")], kind)
        # the same with a template directive in the document (so it does not parse as plain YAML)
        text = 'kind: "Task" # c\nmetadata:\n  name: "t2"\nspec:\n  x: {{ .Values.v }}\n'
        self.assertEqual(self._scan({"tasks/q2.yaml": text}), [("t2", "tasks/q2.yaml")])
        # a quoted name is compared unquoted, as helm renders it
        self.assertNotIn('"', self._scan({"tasks/q.yaml": 'kind: Task\nmetadata:\n  name: "t3"\n'})[0][0])

    def test_a_task_in_an_if_else_next_to_another_kind_is_found(self):
        # CodeRabbit round 3: yaml keeps the last of two top-level kinds, which hid the Task.
        text = ("{{- if .Values.a }}\nkind: Task\nmetadata:\n  name: branch-task\nspec:\n  steps: []\n{{- else }}\n"
                "kind: ConfigMap\nmetadata:\n  name: other\n{{- end }}\n")
        self.assertEqual(self._scan({"tasks/b.yaml": text}), [("branch-task", "tasks/b.yaml")])

    def test_a_quoted_kind_key_in_an_if_else_is_found(self):
        text = ('{{- if .Values.a }}\n"kind": "Task"\nmetadata:\n  name: qk\n{{- else }}\nkind: ConfigMap\nmetadata:\n  name: o\n{{- end }}\n')
        self.assertEqual(self._scan({"tasks/qk.yaml": text}), [("qk", "tasks/qk.yaml")])

    def test_two_branches_declaring_one_task_name_are_refused(self):
        text = ('{{- if .Values.a }}\nkind: Task\nmetadata:\n  name: twice\n{{- else }}\nkind: Task\nmetadata:\n  name: twice\n{{- end }}\n')
        with self.assertRaises(AssertionError):
            self._scan({"tasks/tw.yaml": text})

    def test_an_unclassifiable_template_fails_rather_than_counting_as_non_task(self):
        # CodeRabbit round 3: a document that does not parse and shows no readable kind must not be skipped.
        for text in ("metadata:\n  name: x: y: z\n  [\n", "kind: ConfigMap\n---\nfoo: [unclosed\n"):
            with self.assertRaises(AssertionError):
                self._scan({"tasks/u.yaml": text})
        with self.assertRaises(AssertionError):  # two kinds with no if/else to tell them apart
            self._scan({"tasks/u2.yaml": "kind: Task\nmetadata:\n  name: a\n{{- if .X }}\nkind: Job\n{{- end }}\nspec: [\n"})

    def test_a_task_the_scan_cannot_name_fails_loudly(self):
        for text in ("kind: Task\nmetadata:\n  name: {{ .Values.n }}\n", "kind: Task\nspec: {}\n"):
            with self.assertRaises(AssertionError):
                self._scan({"tasks/x.yaml": text})

    def test_stepaction_scripts_are_counted(self):
        # The CG-3 regression: a step with a `ref` has no script of its own, and a guard that reads only `script:` misses it.
        docs = render([])
        sizes = estimates(docs)
        classify = [b for s, b in sizes["clearance-gate-fetch"][1] if s.startswith("classify (StepAction classify-change)")]
        self.assertEqual(len(classify), 1)
        self.assertGreater(classify[0], 10000, "the classify StepAction's script was not inlined")

    def test_the_guard_would_have_caught_the_one_task_gate(self):
        # clearance-gate's fetch and decide halves, as the one Task they were until 2026-11-26 (131559 bytes live, "argument list too long"):
        # the estimate must put that shape over the limit, or this guard could not have caught it.
        sizes = estimates(render([]))
        joined = sizes["clearance-gate-fetch"][0] + sizes["clearance-gate"][0]
        self.assertGreater(joined, LIMIT)
        self.assertGreater(joined, HARD_CAP * 95 // 100, f"the one-Task estimate ({joined}) is far from the 131559 measured live")


if __name__ == "__main__":
    unittest.main(argv=[a for a in sys.argv if a != "-v"], verbosity=2 if "-v" in sys.argv else 1)
