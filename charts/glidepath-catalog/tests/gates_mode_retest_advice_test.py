#!/usr/bin/env python3
"""Orchestrated gates, GO-4: the advice a gate prints says the right /retest in each mode.

In fan-out mode (gates.mode: fanout, the default) `/retest <gate>-` is right: PaC has a template for each gate. In orchestrated mode no per-gate
template exists, so that command starts nothing, and `/retest gates-` is right. A gate child run is recognised by its label
hangar.io/gates-run, which the step reads through the downward API as GATES_RUN. This test renders clearance-gate, clearance-gate-fetch and
comment-pr-check-result and shows:

  - every step that prints a retest command has GATES_RUN from that pod label, and no command is left as a literal in a script;
  - the fan-out text is exactly what it was: clearance-gate's variable is `/retest clearance-gate-`, comment-pr's name is the gate's own, and the
    filter is `cat`;
  - orchestrated: the variable is `/retest gates-`, the name is `gates`, and the filter turns any `/retest <gate>-` in a gate's own advice (every
    recommendation of comment-pr-check-result, whatever its gate) into `/retest gates-` and touches nothing else.

Run:  python3 charts/glidepath-catalog/tests/gates_mode_retest_advice_test.py     (needs helm, pyyaml, bash)
"""
import os
import re
import subprocess
import unittest

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
CHART = os.path.join(ROOT, "charts", "glidepath-catalog")
VALUES = os.path.join(CHART, "tests", "values.example.yaml")
LABEL = "metadata.labels['hangar.io/gates-run']"


def task(name, *extra):
    r = subprocess.run(["helm", "template", "t", CHART, "-f", VALUES, "--show-only", "templates/tasks/%s.yaml" % name, *extra],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return yaml.safe_load(r.stdout)


def bash(script, gates_run=None):
    env = {"PATH": os.environ["PATH"]}
    if gates_run is not None:
        env["GATES_RUN"] = gates_run
    r = subprocess.run(["bash", "-c", script], capture_output=True, text=True, env=env)
    assert r.returncode == 0, r.stderr
    return r.stdout


def has_gates_run_env(step):
    return any(e.get("valueFrom", {}).get("fieldRef", {}).get("fieldPath") == LABEL and e["name"] == "GATES_RUN" for e in step.get("env", []))


class RetestAdvice(unittest.TestCase):
    def test_clearance_gate_steps_that_advise_read_the_label_and_hold_no_literal_command(self):
        t = task("clearance-gate")
        advising = [s for s in t["spec"]["steps"] if "RETEST_CG" in s["script"]]
        self.assertEqual(sorted(s["name"] for s in advising), ["register", "report"])
        for s in advising:
            self.assertTrue(has_gates_run_env(s), s["name"])
            code = [l for l in s["script"].splitlines() if not l.lstrip().startswith("#") and l.strip() != 'RETEST_CG="/retest clearance-gate-"; [[ -z "${GATES_RUN:-}" ]] || RETEST_CG="/retest gates-"']
            self.assertEqual([l for l in code if re.search(r"/retest clearance-gate-", l)], [], s["name"])
        # the clearance-gate-fetch Task prints no command (it only reports what it saw)
        for s in [x for x in task("clearance-gate-fetch")["spec"]["steps"] if "script" in x]:
            self.assertEqual([m for m in re.findall(r"/retest [a-z-]+-", s["script"])], [], s["name"])

    def test_clearance_gate_variable_in_each_mode(self):
        for step in task("clearance-gate")["spec"]["steps"]:
            if "RETEST_CG" not in step["script"]:
                continue
            line = [l for l in step["script"].splitlines() if l.startswith("RETEST_CG=")][0]
            self.assertEqual(bash(line + '; printf %s "$RETEST_CG"').strip(), "/retest clearance-gate-", "fanout: GATES_RUN unset")
            self.assertEqual(bash(line + '; printf %s "$RETEST_CG"', gates_run="").strip(), "/retest clearance-gate-", "fanout: label absent reads empty")
            self.assertEqual(bash(line + '; printf %s "$RETEST_CG"', gates_run="gates-abcde").strip(), "/retest gates-", "orchestrated")

    def test_comment_pr_steps(self):
        for extra in ([], ["--set", "promotion.enabled=true", "--set", "promotion.pinDigest=true"]):
            t = task("comment-pr-check-result", *extra)
            steps = [s for s in t["spec"]["steps"] if "RETEST_GATE" in s["script"]]
            self.assertEqual(len(steps), len(t["spec"]["steps"]), "every step of the Task has the helper")
            for s in steps:
                self.assertTrue(has_gates_run_env(s), s["name"])
                code = [l for l in s["script"].splitlines() if not l.lstrip().startswith("#")]
                self.assertEqual([l for l in code if "/retest ${GATE_NAME}-" in l], [], s["name"] + ": a command still names the gate directly")
                helper = s["script"].split("source", 1)[0]
                head = "\n".join(l for l in helper.splitlines() if not l.startswith("#!") and not l.startswith("set "))
                self.assertIn("RETEST_GATE=", head)
                # fan-out: the gate's own name and an identity filter
                out = bash('GATE_NAME=sast\n' + head + '\nprintf "%s|" "$RETEST_GATE"; printf "%s" "then \\`/retest qa-\\`" | retest_fix')
                self.assertEqual(out, "sast|then `/retest qa-`")
                # orchestrated: gates, and every per-gate command becomes /retest gates-
                text = "fix it, then `/retest qa-` or /retest clearance-gate- or /retest api-compat-; not /retestx, /api-break-ok r, retest sast-"
                out = bash('GATE_NAME=sast\n' + head + '\nprintf "%s|" "$RETEST_GATE"; printf "%s" "' + text.replace("`", "\\`") + '" | retest_fix', gates_run="gates-xyz")
                self.assertEqual(out, "gates|fix it, then `/retest gates-` or /retest gates- or /retest gates-; not /retestx, /api-break-ok r, retest sast-")

    def test_every_recommendation_command_is_rewritten_in_orchestrated_mode(self):
        """Not a sample: each `/retest <name>-` literally present in the Task's text (every gate's recommendation) goes through the filter."""
        t = task("comment-pr-check-result")
        script = t["spec"]["steps"][0]["script"]
        found = sorted(set(re.findall(r"/retest [a-z][a-z-]*-", script)))
        self.assertGreaterEqual(len(found), 5, found)
        helper = "\n".join(l for l in script.split("source", 1)[0].splitlines() if not l.startswith("#!") and not l.startswith("set "))
        out = bash(helper + '\nprintf "%s\\n" ' + " ".join("'%s'" % f for f in found) + ' | retest_fix', gates_run="gates-xyz")
        self.assertEqual(set(out.split("\n")) - {""}, {"/retest gates-"})
        out = bash(helper + '\nprintf "%s\\n" ' + " ".join("'%s'" % f for f in found) + ' | retest_fix')
        self.assertEqual(sorted(set(out.split("\n")) - {""}), found)

    def test_reports_and_advisory_excerpts_go_through_the_filter(self):
        """A gate's report and an advisory gate's log excerpt carry the gate's own commands. The report's marker line is data Tower parses: untouched."""
        for extra in ([], ["--set", "gateReports.transport=log"]):
            script = task("comment-pr-check-result", *extra)["spec"]["steps"][0]["script"]
            lines = [l.strip() for l in script.splitlines()]
            self.assertIn('excerpt="$(log_tail "${pod_name}" | retest_fix)"', lines)
            fix = [l for l in lines if l.startswith("report=") and "retest_fix" in l]
            self.assertEqual(len(fix), 1)
            self.assertLess(lines.index(fix[0]), lines.index('body="${report}"'), "filtered before it is used")
            helper = "\n".join(l for l in script.split("source", 1)[0].splitlines() if not l.startswith("#!") and not l.startswith("set "))
            marker = '<!-- glidepath:api-compat {"reason":"/retest api-compat-"} -->'
            report = "accept it, then `/retest api-compat-`.\n\n" + marker
            run = "GATE_NAME=api-compat\n" + helper + "\nreport='" + report + "'\n" + fix[0] + '\nprintf %s "$report"'
            self.assertEqual(bash(run), report, "fan-out")
            self.assertEqual(bash(run, gates_run="gates-xyz"), "accept it, then `/retest gates-`.\n\n" + marker)


if __name__ == "__main__":
    unittest.main()
