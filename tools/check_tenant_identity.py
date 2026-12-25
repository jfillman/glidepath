#!/usr/bin/env python3
"""Check the identity files of a tenants repository before the onboarding ApplicationSets read them.

    check_tenant_identity.py [<tenants repository root>]     (default: the current directory)

The ApplicationSets run with `missingkey=invalid`: a missing field raises no error and becomes the text `<no value>`
in an Application. Exit 0 when every file is sound, 1 with one line per fault, 2 when there is no tenants/ directory.
A fault names the file and the field, never a value: the tenants repository may be private.

Where the fields come from. The four ApplicationSets are:
  [G] glidepath  charts/glidepath-control-plane/templates/argocd/tenant-onboarding-applicationset.yaml
                 reads tenants/<app>/identity.yaml; Application <appName>-cicd, namespace argocd
  [P] apron      templates/02-argocd-apps/tenant-appprojects/applicationset.yaml
                 reads tenants/<app>/identity.yaml; Application <appName>-onboarding, namespace argocd-apps
  [O] apron      templates/02-argocd-apps/tenant-onboarding/chart/applicationset.tmpl.yaml and templates/render.yaml
                 reads tenants/<app>/<env>/identity.yaml; Application <appName>-<env>, namespace argocd-apps
  [X] apron      templates/02-argocd-apps/xr-requests/applicationset.yaml
                 reads only platformIdentity.type; Application <folder>-xr-requests, namespace argocd-apps
A change to any of them needs the same change here.
"""

import re
import sys
from pathlib import Path

import yaml

TYPES = ("app", "infra")

# tenants/<app>/identity.yaml, under platformIdentity: the fields used without a default.
APP_REQUIRED = (
    "appName",           # [G] name, namespace, values file path, valuesObject; [P] name, label, valuesObject
    "type",              # [G] namespace, valuesObject; [P] and [X] default it, and allow app or infra
    "appRepoUrl",        # [G] second source and valuesObject; [P] valuesObject
    "githubOwner",       # [G] valuesObject
    "catalogNamespace",  # [G] valuesObject
)
# Used with `default ""` by [G] and [P], so it may be absent or empty.
APP_DEFAULTED = ("gitopsRepoUrl",)

# tenants/<app>/<env>/identity.yaml, top level: the fields used without a default.
ENV_REQUIRED = (
    "appName",        # [O] name, project, labels, valuesObject, namespace
    "env",            # [O] name, labels, valuesObject, value file paths, namespace
    "gitopsRepoUrl",  # [O] the `ref: appsrc` source
)
# Optional fields of the same file. [O] gives each a default, which covers an absent field only.
ENV_OPTIONAL_STRINGS = ("runtime",)                                   # [O] dig "runtime" ""
ENV_CHART_STRINGS = ("repoURL", "path", "chart", "targetRevision")    # [O] dig "chart" <field>
ENV_OPTIONAL_FLAGS = (
    "clearanceGate",       # [O] generator selector: compares with the text "true"
    "configMapGenerator",  # [O] templatePatch: any non-empty text counts as true
)


class Loader(yaml.SafeLoader):
    """SafeLoader, reading the scalars Argo CD's parser (go-yaml v2) reads differently from PyYAML the way Argo CD does."""


Loader.bool_values = {**yaml.SafeLoader.bool_values, "y": True, "n": False}
Loader.add_implicit_resolver("tag:yaml.org,2002:bool", re.compile(r"^[yYnN]$"), list("yYnN"))
Loader.add_implicit_resolver(
    "tag:yaml.org,2002:float", re.compile(r"^[-+]?[0-9]+(\.[0-9]*)?[eE][-+]?[0-9]+$"), list("-+0123456789"))


def shown(path):
    text = str(path)
    return text if text.isprintable() else ascii(text)


class Check:
    def __init__(self, root):
        self.root = root
        self.faults = []
        self.names = {}  # (namespace, Application name) -> what gives it

    def fault(self, path, message):
        self.faults.append(f"{shown(path.relative_to(self.root))}: {message}")

    def load(self, path):
        """The file's top-level mapping, or None after reporting why there is none."""
        try:
            data = yaml.load(path.read_text(encoding="utf-8"), Loader=Loader)  # a SafeLoader
        except yaml.MarkedYAMLError as e:
            # The parser's own message quotes the file, so only the position is reported.
            mark = e.problem_mark or e.context_mark
            where = f" at line {mark.line + 1}, column {mark.column + 1}" if mark else ""
            self.fault(path, f"YAML does not parse{where}")
        except Exception as e:  # any other message may quote the file too
            self.fault(path, f"cannot be read as YAML ({type(e).__name__})")
        else:
            if isinstance(data, dict):
                return data
            self.fault(path, "the file is not a mapping of fields")
        return None

    def required(self, path, mapping, key, field):
        """The field's text, or None after reporting why it cannot be used."""
        if key not in mapping:
            self.fault(path, f"{field}: missing")
        elif mapping[key] is None or (isinstance(mapping[key], str) and not mapping[key].strip()):
            self.fault(path, f"{field}: empty")
        elif not isinstance(mapping[key], str):
            self.fault(path, f"{field}: must be a string, is {kind(mapping[key])} (quote it)")
        else:
            return mapping[key]
        return None

    def name(self, namespace, name, source):
        self.names.setdefault((namespace, name), []).append(source)

    def app_file(self, path):
        data = self.load(path)
        if data is None:
            return
        identity = data.get("platformIdentity")
        if not isinstance(identity, dict):
            self.fault(path, "platformIdentity: " + ("missing" if identity is None else "must be a mapping"))
            return
        values = {k: self.required(path, identity, k, f"platformIdentity.{k}") for k in APP_REQUIRED}
        for key in APP_DEFAULTED:
            if identity.get(key) is not None and not isinstance(identity[key], str):
                self.fault(path, f"platformIdentity.{key}: must be a string, is {kind(identity[key])}")
        if values["type"] is not None and values["type"] not in TYPES:
            self.fault(path, "platformIdentity.type: must be app or infra")
        app = values["appName"]
        if app is None:
            return
        if app != path.parent.name:
            self.fault(path, "platformIdentity.appName: differs from the folder name")
        source = shown(path.relative_to(self.root))
        self.name("argocd", f"{app}-cicd", source)
        self.name("argocd-apps", f"{app}-onboarding", source)

    def env_file(self, path):
        data = self.load(path)
        if data is None:
            return
        values = {k: self.required(path, data, k, k) for k in ENV_REQUIRED}
        if "type" in data and data["type"] not in TYPES:  # [O] namespace: dig "type" "app"
            self.fault(path, "type: must be app or infra")
        for key in ENV_OPTIONAL_STRINGS:
            if key in data and not isinstance(data[key], str):
                self.fault(path, f"{key}: must be a string, is {kind(data[key])}")
        if "chart" in data:
            if not isinstance(data["chart"], dict):
                self.fault(path, "chart: must be a mapping")
            else:
                for key in ENV_CHART_STRINGS:
                    if key in data["chart"] and not isinstance(data["chart"][key], str):
                        self.fault(path, f"chart.{key}: must be a string, is {kind(data['chart'][key])}")
        for key in ENV_OPTIONAL_FLAGS:
            # clearanceGate is compared as text, so "true" and "false" work as well as true and false.
            allowed = (True, False, "true", "false") if key == "clearanceGate" else (True, False)
            if key in data and not any(type(data[key]) is type(a) and data[key] == a for a in allowed):
                self.fault(path, f"{key}: must be true or false")
        if values["appName"] is not None and values["appName"] != path.parent.parent.name:
            self.fault(path, "appName: differs from the app folder name")
        if values["env"] is not None and values["env"] != path.parent.name:
            self.fault(path, "env: differs from the environment folder name")
        if values["appName"] is not None and values["env"] is not None:
            self.name("argocd-apps", f"{values['appName']}-{values['env']}", shown(path.relative_to(self.root)))

    def run(self):
        """Check every identity file and return how many there are."""
        tenants = self.root / "tenants"
        files = sorted(tenants.rglob("identity.yaml"))
        for path in files:
            depth = len(path.relative_to(tenants).parts)
            if depth == 2:
                self.app_file(path)
            elif depth == 3:
                self.env_file(path)
            else:
                self.fault(path, "no ApplicationSet reads an identity file at this depth")
        for folder in sorted(p for p in tenants.iterdir() if p.is_dir()):  # [X] one Application per folder
            self.name("argocd-apps", f"{folder.name}-xr-requests", f"the folder {shown(folder.relative_to(self.root))}")
        for (namespace, _), sources in sorted(self.names.items()):
            if len(sources) > 1:
                self.faults.append(f"{' and '.join(sources)}: give the same Application name in namespace {namespace}")
        return len(files)


def kind(value):
    if value is None:
        return "empty"
    return {bool: "a boolean", int: "a number", float: "a number", list: "a list", dict: "a mapping", str: "a string"}.get(
        type(value), f"a {type(value).__name__}")


def main(argv):
    if len(argv) > 2 or (len(argv) == 2 and argv[1].startswith("-")):
        print(__doc__, file=sys.stderr)
        return 2
    root = Path(argv[1] if len(argv) == 2 else ".")
    if not (root / "tenants").is_dir():
        print("no tenants/ directory: is this a tenants repository?", file=sys.stderr)
        return 2
    check = Check(root)
    count = check.run()
    for line in check.faults:
        print(line)
    print(f"{count} identity file(s) checked, {len(check.faults)} fault(s)")
    return 1 if check.faults else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
