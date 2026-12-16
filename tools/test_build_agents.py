#!/usr/bin/env python3
"""The build agents are listed in three places, and they must name the same agents.

  schemas/cicd.schema.json       the names cicd.yaml may use (build.agent's enum)
  catalog/lib/build-agents.env   the image each name runs as; stage-preflight fails a name it cannot find here
  docs/user/cicd-yaml-reference.md   the list people read

Run:  python3 tools/test_build_agents.py   (no dependencies)
"""
import json
import os
import re
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))


def read(*path):
    with open(os.path.join(ROOT, *path), encoding="utf-8") as f:
        return f.read()


def schema_agents():
    return json.loads(read("schemas", "cicd.schema.json"))["properties"]["build"]["properties"]["agent"]["enum"]


def image_entries():
    lines = [line.strip() for line in read("catalog", "lib", "build-agents.env").splitlines()]
    return [tuple(line.split("=", 1)) for line in lines if line and not line.startswith("#")]


def documented_agents():
    m = re.search(r"# REQUIRED\. One of: (.*?)\.\n", read("docs", "user", "cicd-yaml-reference.md"), re.S)
    assert m, "the build.agent list was not found in docs/user/cicd-yaml-reference.md"
    return [name.strip() for name in re.sub(r"\n\s*#", " ", m.group(1)).split(",")]


class BuildAgents(unittest.TestCase):
    def test_every_agent_has_one_image_and_every_image_an_agent(self):
        agents, names = schema_agents(), [name for name, _ in image_entries()]
        self.assertTrue(agents)
        self.assertEqual(len(names), len(set(names)), "an agent is mapped twice")
        self.assertEqual(sorted(agents), sorted(names))

    def test_every_image_has_a_tag(self):
        for name, image in image_entries():
            self.assertRegex(image, r"^[a-z0-9.-]+/\S+:[A-Za-z0-9._-]+$", name)

    def test_the_reference_lists_every_agent(self):
        self.assertEqual(sorted(schema_agents()), sorted(documented_agents()))


if __name__ == "__main__":
    unittest.main(verbosity=2)
