#!/usr/bin/env python3
"""Tests for check_tenant_identity.py: one fixture tenants repository per fault under testdata/tenant-identity/."""

import subprocess
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
FIXTURES = HERE / "testdata" / "tenant-identity"

A = "tenants/alpha/identity.yaml"
E = "tenants/alpha/prod/identity.yaml"

# fixture -> the exact fault lines it must produce
FAULTS = {
    "yaml-does-not-parse": [f"{A}: YAML does not parse at line 3, column 1"],
    "app-field-missing": [f"{A}: platformIdentity.githubOwner: missing"],
    "app-field-empty": [f"{A}: platformIdentity.catalogNamespace: empty"],
    "app-field-not-a-string": [f"{A}: platformIdentity.githubOwner: must be a string, is a boolean (quote it)"],
    "app-field-short-boolean": [
        f"{A}: platformIdentity.githubOwner: must be a string, is a boolean (quote it)",
        f"{A}: platformIdentity.catalogNamespace: must be a string, is a number (quote it)",
    ],
    "app-type-unknown": [f"{A}: platformIdentity.type: must be app or infra"],
    "app-folder-differs": [f"{A}: platformIdentity.appName: differs from the folder name"],
    "env-field-missing": [f"{E}: gitopsRepoUrl: missing"],
    "env-field-empty": [f"{E}: gitopsRepoUrl: empty"],
    "env-field-not-a-string": [f"{E}: gitopsRepoUrl: must be a string, is a list (quote it)"],
    "env-app-folder-differs": [f"{E}: appName: differs from the app folder name"],
    "env-env-folder-differs": [f"{E}: env: differs from the environment folder name"],
    "env-optional-wrong-type": [
        f"{E}: runtime: must be a string, is a number",
        f"{E}: clearanceGate: must be true or false",
    ],
    "same-name-two-envs": [
        "tenants/shop/web-prod/identity.yaml and tenants/shop-web/prod/identity.yaml: "
        "give the same Application name in namespace argocd-apps"
    ],
    "same-name-env-and-appproject": [
        "tenants/alpha/identity.yaml and tenants/alpha/onboarding/identity.yaml: "
        "give the same Application name in namespace argocd-apps"
    ],
    "misplaced-file": [
        "tenants/alpha/prod/extra/identity.yaml: no ApplicationSet reads an identity file at this depth"
    ],
}


def run(root):
    return subprocess.run(
        [sys.executable, str(HERE / "check_tenant_identity.py"), str(root)], capture_output=True, text=True)


class CheckTenantIdentity(unittest.TestCase):
    def test_every_fixture_has_an_expectation(self):
        self.assertEqual(sorted(p.name for p in FIXTURES.iterdir()), sorted([*FAULTS, "sound"]))

    def test_sound_repository_passes(self):
        result = run(FIXTURES / "sound")
        self.assertEqual((result.returncode, result.stdout), (0, "5 identity file(s) checked, 0 fault(s)\n"))

    def test_each_fault_fails(self):
        for case, lines in FAULTS.items():
            with self.subTest(case):
                result = run(FIXTURES / case)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertEqual(sorted(result.stdout.splitlines()[:-1]), sorted(lines))

    def test_output_holds_no_values(self):
        for case in FAULTS:
            with self.subTest(case):
                result = run(FIXTURES / case)
                self.assertNotIn("example", result.stdout + result.stderr)

    def test_no_tenants_directory_is_not_a_pass(self):
        self.assertEqual(run(HERE / "testdata").returncode, 2)


if __name__ == "__main__":
    unittest.main()
