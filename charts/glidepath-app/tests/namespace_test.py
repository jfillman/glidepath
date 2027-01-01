#!/usr/bin/env python3
"""The app's pipeline Namespace (templates/namespace.yaml, OFF-2): rendered once for every kind of app, with the labels
the shared credentials and Pod Security need, kept by Argo CD's prune, and owned by this chart alone. What Argo CD does with
it is tested in hack/ci/offboarding-kind. Needs helm and pyyaml.
"""
import glob
import os
import subprocess
import tempfile
import unittest

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
APP = os.path.join(ROOT, "charts", "glidepath-app")
CONTROL_PLANE = os.path.join(ROOT, "charts", "glidepath-control-plane")
FIXTURE = os.path.join(APP, "tests", "fixtures", "control-plane-values.yaml")
LABELS = {
    "hangar.io/managed-secrets": "true", "hangar.io/registry-push": "true",
    "pod-security.kubernetes.io/enforce": "baseline", "pod-security.kubernetes.io/enforce-version": "latest",
    "pod-security.kubernetes.io/warn": "baseline", "pod-security.kubernetes.io/warn-version": "latest",
    "pod-security.kubernetes.io/audit": "baseline", "pod-security.kubernetes.io/audit-version": "latest",
}


def helm(*args):
    p = subprocess.run(["helm", "template", *args], capture_output=True, text=True)
    assert p.returncode == 0, p.stderr
    return [d for d in yaml.safe_load_all(p.stdout) if d]


def namespaces(*args):
    """The pipeline namespaces: argocd/release-application.yaml also renders a Namespace per same-cluster Flight environment."""
    return [d for d in helm("example-app-cicd", APP, *args, "-f", FIXTURE)
            if d["kind"] == "Namespace" and d["metadata"]["name"].endswith("-cicd")]


class PipelineNamespace(unittest.TestCase):
    def check(self, found, name="app-example-app-cicd"):
        self.assertEqual([n["metadata"]["name"] for n in found], [name])
        self.assertEqual(found[0]["metadata"]["labels"], LABELS)
        # Exactly this: Delete=false here would leave the namespace behind when the app is removed.
        self.assertEqual(found[0]["metadata"]["annotations"], {"argocd.argoproj.io/sync-options": "Prune=false"})

    def test_every_example_renders_it_once_with_and_without_a_release_namespace(self):
        files = glob.glob(os.path.join(ROOT, "docs", "user", "examples", "*.yaml"))
        self.assertTrue(files)
        for path in files:
            for extra in ([], ["--namespace", "app-example-app-cicd"]):
                with self.subTest(example=os.path.basename(path), extra=extra):
                    self.check(namespaces(*extra, "-f", path))

    def test_a_checks_only_repository_has_it(self):
        with tempfile.NamedTemporaryFile("w", suffix=".yaml") as f:
            f.write("apiVersion: platform/v1\nkind: PipelineConfig\n")
            f.flush()
            self.check(namespaces("-f", f.name))

    def test_an_infra_service_has_its_own_prefix(self):
        example = sorted(glob.glob(os.path.join(ROOT, "docs", "user", "examples", "*.yaml")))[0]
        found = namespaces("-f", example, "--set", "platformIdentity.type=infra")
        self.check(found, "infra-example-app-cicd")

    def test_nothing_else_makes_or_labels_it_and_the_project_allows_it(self):
        docs = {d["kind"]: d for d in helm(
            "glidepath-control-plane", CONTROL_PLANE, "--set", "clusterName=example-dev",
            "--set", "platformCicdRepoUrl=https://github.com/example-org/glidepath.git",
            "--set", "tenantsRepoUrl=https://github.com/example-org/tenants.git",
            "--show-only", "templates/argocd/tenant-onboarding-applicationset.yaml",
            "--show-only", "templates/argocd/onboarding-appproject.yaml")}
        spec = docs["ApplicationSet"]["spec"]["template"]["spec"]
        self.assertEqual(spec["syncPolicy"], {"automated": {"prune": True, "selfHeal": True}})
        # Losing the ApplicationSet loses every pipeline namespace: Argo CD asks a person first.
        self.assertEqual(docs["ApplicationSet"]["metadata"]["annotations"],
                         {"argocd.argoproj.io/sync-options": "Prune=confirm,Delete=confirm"})
        # The project outlives the Applications in it, or their finalizers could not run.
        self.assertEqual(docs["AppProject"]["metadata"]["finalizers"], ["resources-finalizer.argocd.argoproj.io"])
        self.assertEqual(spec["project"], docs["AppProject"]["metadata"]["name"])
        self.assertIn({"group": "", "kind": "Namespace"}, docs["AppProject"]["spec"]["clusterResourceWhitelist"])


if __name__ == "__main__":
    unittest.main()
