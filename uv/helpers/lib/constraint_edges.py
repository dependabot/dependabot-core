import json
import os
import re
import subprocess
import sys
from collections import defaultdict
from urllib.parse import urlsplit

from packaging.requirements import InvalidRequirement, Requirement
from packaging.specifiers import InvalidSpecifier, SpecifierSet
from packaging.utils import canonicalize_name
from packaging.version import Version

# Python releases a constraints file may be installed with when the project
# does not narrow the range further.
KNOWN_PYTHONS = [f"3.{minor}.0" for minor in range(8, 16)]

# Wheels for other platforms can declare different dependencies, so their
# metadata is checked too. pip expands each macOS tag to compatible tags.
PLATFORMS = ["win_amd64", "macosx_14_0_arm64", "macosx_14_0_x86_64"]

HOST_SPECIFIC = re.compile(
    r"\b(extra|sys_platform|platform_\w+|os_name|implementation_\w+)\b"
)
NETWORK_ERROR = re.compile(
    r"Retrying|Could not fetch|connection|proxy|timed out|SSLError", re.I
)


def exact_version(requirement):
    for spec in requirement.specifier:
        if spec.operator in ("==", "===") and "*" not in spec.version:
            return spec.version


def environments(python, python_requirement=None):
    specifiers = []
    for raw in python_requirement or []:
        try:
            specifiers.append(SpecifierSet(raw))
        except InvalidSpecifier:
            continue
    versions = {python, *KNOWN_PYTHONS}
    versions = {
        version for version in versions
        if all(spec.contains(version, prereleases=True)
               for spec in specifiers)
    } or {python}
    return [
        {
            "python_full_version": version,
            "python_version": ".".join(version.split(".")[:2]),
        }
        for version in sorted(versions, key=Version)
    ]


def applies(requirement, envs):
    if not requirement.marker:
        return True
    # Do not exclude possible edges based on the updater host platform.
    if HOST_SPECIFIC.search(str(requirement.marker)):
        return True
    return any(requirement.marker.evaluate(env) for env in envs)


def read_pins(contents, envs):
    pins = {}
    ambiguous = set()
    bounds = defaultdict(list)
    parents = defaultdict(set)
    for content in contents:
        child = None
        multiline = False
        content = content.replace("\r\n", "\n").replace("\r", "\n")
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
                if not version or not applies(req, envs):
                    continue
                child = canonicalize_name(req.name)
                bounds[child].extend(
                    spec for spec in req.specifier
                    if spec.operator not in ("==", "===")
                    or "*" in spec.version
                )
                if child in pins and Version(pins[child]) != Version(version):
                    ambiguous.add(child)
                pins.setdefault(child, version)
            if child and comment == "via":
                multiline = True
            elif child and (multiline or comment.startswith("via ")):
                for name in comment.removeprefix("via ").split(","):
                    parents[child].add(canonicalize_name(name.strip()))
    return pins, parents, bounds, ambiguous


def pip_command(versions, indexes, python, platform=None):
    command = [
        sys.executable, "-I", "-m", "pip", "install", "--dry-run",
        "--report", "-", "--quiet", "--disable-pip-version-check",
        "--no-input", "--no-deps", "--ignore-installed",
        "--only-binary=:all:", "--python-version", python,
        "--retries", "2", "--timeout", "10",
    ]
    if platform:
        command.extend(["--platform", platform])
    # pip ignores plain HTTP indexes unless their hosts are trusted.
    for url in indexes:
        parts = urlsplit(url)
        if parts.scheme == "http" and parts.hostname:
            host = parts.hostname
            if parts.port is not None:
                host = f"{host}:{parts.port}"
            command.extend(["--trusted-host", host])
    command.extend(
        f"{name}=={Version(version)}" for name, version in versions.items()
    )
    return command


def run_pip(versions, indexes, python, platform=None):
    # Use Simple API metadata without installing distributions, building
    # sdists or following arbitrary dependency URLs.
    env = dict(os.environ, PIP_INDEX_URL=indexes[0],
               PIP_EXTRA_INDEX_URL=" ".join(indexes[1:]),
               PIP_CONFIG_FILE=os.devnull)
    command = pip_command(versions, indexes, python, platform)
    result = subprocess.run(
        command, env=env, capture_output=True, check=True, timeout=120
    )
    return json.loads(result.stdout)["install"]


def platform_requirements(versions, indexes, python, platform):
    try:
        items = run_pip(versions, indexes, python, platform)
    except subprocess.CalledProcessError as error:
        stderr = error.stderr or b""
        if isinstance(stderr, bytes):
            stderr = stderr.decode(errors="replace")
        # A release without a wheel for this platform has no edges there.
        if ("No matching distribution" in stderr
                and not NETWORK_ERROR.search(stderr)):
            return {}
        raise
    return {
        canonicalize_name(item["metadata"]["name"]):
            item["metadata"].get("requires_dist") or []
        for item in items
    }


def is_pure(item):
    url = (item.get("download_info") or {}).get("url") or ""
    return url.rsplit("/", 1)[-1].endswith("-none-any.whl")


def release_metadata(versions, indexes, python):
    metadata = {}
    platform_specific = {}
    for item in run_pip(versions, indexes, python):
        info = item["metadata"]
        name = canonicalize_name(info["name"])
        if Version(info["version"]) != Version(versions[name]):
            raise ValueError("unexpected release")
        requires_python = SpecifierSet(info.get("requires_python") or "")
        if not requires_python.contains(python):
            raise ValueError("unsupported Python")
        metadata[name] = list(info.get("requires_dist") or [])
        if not is_pure(item):
            platform_specific[name] = versions[name]
    if metadata.keys() != versions.keys():
        raise ValueError("missing metadata")
    for platform in PLATFORMS if platform_specific else []:
        extra = platform_requirements(
            platform_specific, indexes, python, platform
        )
        for name, requirements in extra.items():
            metadata[name].extend(
                req for req in requirements if req not in metadata[name]
            )
    return {
        name: [Requirement(req) for req in requirements]
        for name, requirements in metadata.items()
    }


def changed_pins(pins, baseline, target):
    changed = set()
    for raw, version in (baseline or {}).items():
        name = canonicalize_name(raw)
        if name != target and name in pins and (
            Version(pins[name]) != Version(version)
        ):
            changed.add(name)
    return changed


def plan(contents, target, candidate, indexes, python,
         python_requirement=None, baseline=None):
    envs = environments(python, python_requirement)
    pins, parents, bounds, ambiguous = read_pins(contents, envs)
    target = canonicalize_name(target)
    if target not in pins:
        return {}
    # Files from different install roots may pin a package differently.
    if target in ambiguous:
        return None
    if not all(spec.contains(candidate) for spec in bounds[target]):
        return None
    # Pins already changed by this group may have new, unannotated edges.
    changed = changed_pins(pins, baseline, target)
    annotated = parents[target].intersection(pins) or any(
        target in parents[name] for name in pins
    )
    if not annotated and not changed:
        return {}
    updates = {target: candidate}
    metadata = release_metadata(updates, indexes, python)
    for req in metadata[target]:
        name = canonicalize_name(req.name)
        if name == target or name not in pins or not applies(req, envs):
            continue
        if name in ambiguous:
            return None
        if req.specifier.contains(pins[name]):
            continue
        version = exact_version(req)
        if (not version or Version(version) <= Version(pins[name])
                or target not in parents[name]):
            return None
        updates[name] = version

    # Only parents of changed pins need checking in the reverse direction.
    sources = set(updates) | changed
    for name in updates:
        sources.update(parents[name].intersection(pins))
    sources.remove(target)
    if sources & ambiguous:
        return None
    if sources:
        versions = {n: updates.get(n, pins[n]) for n in sources}
        metadata.update(release_metadata(versions, indexes, python))
    for source, requirements in metadata.items():
        for req in requirements:
            name = canonicalize_name(req.name)
            if name not in pins or (
                source not in updates and name not in updates
            ):
                continue
            if not applies(req, envs):
                continue
            if name in ambiguous:
                return None
            pinned = updates.get(name, pins[name])
            if req.url or not req.specifier.contains(pinned):
                return None
    del updates[target]
    return {name: [pins[name], version] for name, version in updates.items()}


def resolve(*args):
    try:
        return plan(*args)
    except (ValueError, KeyError, OSError, subprocess.SubprocessError):
        return None
