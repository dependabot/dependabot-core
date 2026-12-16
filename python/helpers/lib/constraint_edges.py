import json
import os
import re
import subprocess
import sys
from collections import defaultdict

from packaging.requirements import InvalidRequirement, Requirement
from packaging.specifiers import SpecifierSet
from packaging.utils import canonicalize_name
from packaging.version import Version


def exact_version(requirement):
    for spec in requirement.specifier:
        if spec.operator in ("==", "===") and "*" not in spec.version:
            return spec.version


def applies(requirement, environment):
    if not requirement.marker:
        return True
    # Do not exclude possible edges based on the updater host platform.
    if re.search(r"\b(extra|sys_platform|platform_\w+|os_name|implementation_\w+)\b",
                 str(requirement.marker)):
        return True
    return requirement.marker.evaluate(environment)


def read_pins(contents, environment):
    pins = {}
    bounds = defaultdict(list)
    parents = defaultdict(set)
    for content in contents:
        child = None
        multiline = False
        for line in content.replace("\\\n", " ").splitlines():
            text, _, comment = line.partition("#")
            comment = comment.strip()
            if text.strip():
                child = None
                multiline = False
                try:
                    req = Requirement(text.split("--hash")[0].strip())
                except InvalidRequirement:
                    continue
                version = exact_version(req)
                if not version or not applies(req, environment):
                    continue
                child = canonicalize_name(req.name)
                bounds[child].extend(spec for spec in req.specifier
                                     if spec.operator not in ("==", "===") or "*" in spec.version)
                if child in pins and pins[child] != version:
                    raise ValueError("ambiguous constraint")
                pins[child] = version
            if child and comment == "via":
                multiline = True
            elif child and (multiline or comment.startswith("via ")):
                for name in comment.removeprefix("via ").split(","):
                    parents[child].add(canonicalize_name(name.strip()))
    return pins, parents, bounds


def release_metadata(versions, indexes, python):
    # Use Simple API metadata without installing distributions, building
    # sdists or following arbitrary dependency URLs.
    env = dict(os.environ, PIP_INDEX_URL=indexes[0],
               PIP_EXTRA_INDEX_URL=" ".join(indexes[1:]), PIP_CONFIG_FILE=os.devnull)
    command = [
        sys.executable, "-I", "-m", "pip", "install", "--dry-run", "--report", "-",
        "--quiet", "--disable-pip-version-check", "--no-input", "--no-deps",
        "--ignore-installed", "--only-binary=:all:", "--python-version", python,
        "--retries", "0", "--timeout", "5",
    ]
    command.extend(f"{name}=={Version(version)}" for name, version in versions.items())
    result = subprocess.run(command, env=env, capture_output=True, check=True, timeout=30)
    metadata = {}
    for item in json.loads(result.stdout)["install"]:
        info = item["metadata"]
        name = canonicalize_name(info["name"])
        if Version(info["version"]) != Version(versions[name]):
            raise ValueError("unexpected release")
        if not SpecifierSet(info.get("requires_python") or "").contains(python):
            raise ValueError("unsupported Python")
        metadata[name] = [Requirement(r) for r in info.get("requires_dist") or []]
    if metadata.keys() != versions.keys():
        raise ValueError("missing metadata")
    return metadata


def plan(contents, target, candidate, indexes, python):
    environment = {"python_full_version": python, "python_version": ".".join(python.split(".")[:2])}
    pins, parents, bounds = read_pins(contents, environment)
    target = canonicalize_name(target)
    if target not in pins:
        return {}
    if not all(spec.contains(candidate) for spec in bounds[target]):
        return None
    if not parents[target].intersection(pins) and not any(target in parents[name] for name in pins):
        return {}
    updates = {target: candidate}
    metadata = release_metadata(updates, indexes, python)
    for req in metadata[target]:
        name = canonicalize_name(req.name)
        if name == target:
            continue
        if name not in pins or not applies(req, environment) or req.specifier.contains(pins[name]):
            continue
        version = exact_version(req)
        if not version or Version(version) <= Version(pins[name]) or target not in parents[name]:
            return None
        updates[name] = version

    # Only parents of changed pins need checking in the reverse direction.
    sources = set(updates)
    for name in updates:
        sources.update(parents[name].intersection(pins))
    sources.remove(target)
    if sources:
        versions = {n: updates.get(n, pins[n]) for n in sources}
        metadata.update(release_metadata(versions, indexes, python))
    for source, requirements in metadata.items():
        for req in requirements:
            name = canonicalize_name(req.name)
            if name not in pins or (source not in updates and name not in updates):
                continue
            if not applies(req, environment):
                continue
            if req.url or not req.specifier.contains(updates.get(name, pins[name])):
                return None
    del updates[target]
    return {name: [pins[name], version] for name, version in updates.items()}


def resolve(*args):
    try:
        return plan(*args)
    except (ValueError, KeyError, OSError, subprocess.SubprocessError):
        return None
