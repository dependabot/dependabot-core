import hashlib
import re
from collections import defaultdict
from email.parser import BytesParser
from io import BytesIO
from time import monotonic
from urllib.parse import urljoin, urlsplit
from zipfile import BadZipFile, ZipFile

from pip._internal.index.collector import IndexContent, parse_links
from pip._internal.network.session import PipSession
from pip._vendor.requests.exceptions import RequestException
from packaging.requirements import InvalidRequirement, Requirement
from packaging.specifiers import InvalidSpecifier, SpecifierSet
from packaging.utils import canonicalize_name, parse_wheel_filename
from packaging.version import InvalidVersion, Version

PYTHON_MARKER = re.compile(
    r'(python_version|python_full_version) (==|!=|[<>]=?) "(\d+\.\d+'
    r'(?:\.\d+)?)"'
)
METADATA_LIMIT = 1024 * 1024
ARTIFACT_LIMIT = 16 * METADATA_LIMIT


def exact_version(requirement):
    for spec in requirement.specifier:
        if spec.operator in ("==", "===") and "*" not in spec.version:
            return spec.version


def could_apply(specifiers, extra):
    if not specifiers and not extra:
        return True

    try:
        combined = SpecifierSet(",".join([*specifiers, extra]))
    except InvalidSpecifier:
        return True

    candidates = set()
    for specifier in combined:
        version_text = specifier.version.removesuffix(".*")
        try:
            version = Version(version_text)
        except InvalidVersion:
            return True
        if version.is_prerelease or version.is_postrelease or version.local:
            return True

        parts = list(version.release)
        parts.extend([0] * max(0, 3 - len(parts)))
        candidates.add(Version(".".join(map(str, parts))))
        for index, part in enumerate(parts):
            for delta in (-1, 1):
                if part + delta < 0:
                    continue
                nearby = parts[:]
                nearby[index] += delta
                candidates.add(Version(".".join(map(str, nearby))))
        if len(version.release) < 3:
            nearby = parts[:]
            nearby[-1] += 1
            candidates.add(Version(".".join(map(str, nearby))))

    return any(
        combined.contains(candidate, prereleases=True)
        for candidate in candidates
    )


def applies(requirement, specifiers):
    # Keep markers we cannot prove impossible, including compound markers
    # and markers that depend on the target platform or installed extras.
    match = PYTHON_MARKER.fullmatch(str(requirement.marker))
    if not match:
        return True
    variable, op, version = match.groups()
    if variable == "python_version":
        if version.count(".") != 1:
            return True
        if op in ("==", "!="):
            version += ".*"
        elif op in (">", "<="):
            major, minor = version.split(".")
            version = f"{major}.{int(minor) + 1}"
            op = ">=" if op == ">" else "<"
    return could_apply(specifiers, op + version)


def read_pins(contents, specifiers):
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
                if not version or not applies(req, specifiers):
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


def bounded_body(response, limit, deadline):
    data = BytesIO()
    for chunk in response.iter_content(chunk_size=65536):
        data.write(chunk)
        if data.tell() > limit or monotonic() > deadline:
            raise ValueError("artifact exceeds size or time budget")
    return data.getvalue()


def project_links(session, index, name, deadline):
    path = f"{index.rstrip('/')}/{name}/"
    if urlsplit(path).scheme == "file":
        path = urljoin(path, "index.html")
    headers = {"Accept": "application/vnd.pypi.simple.v1+json, text/html"}
    with session.get(path, headers=headers, stream=True) as response:
        if response.status_code == 404:
            return []
        response.raise_for_status()
        content = IndexContent(
            bounded_body(response, ARTIFACT_LIMIT, deadline),
            response.headers["Content-Type"],
            response.encoding,
            response.url,
        )
    return parse_links(content)


def wheel_metadata(session, link, cache, deadline):
    sidecar = link.metadata_link()
    hashes = link.metadata_file_data.hashes if sidecar else None
    key = (hashes or {}).get("sha256")
    if key and key in cache:
        return cache[key]
    source = sidecar or link
    if not session.is_secure_origin(source):
        raise ValueError("untrusted wheel origin")
    limit = METADATA_LIMIT if sidecar else ARTIFACT_LIMIT
    with session.get(source.url_without_fragment, stream=True) as response:
        response.raise_for_status()
        data = bounded_body(response, limit, deadline)
    if not sidecar:
        with ZipFile(BytesIO(data)) as wheel:
            entries = [
                entry for entry in wheel.infolist()
                if re.fullmatch(r"[^/]+\.dist-info/METADATA", entry.filename)
            ]
            if len(entries) != 1 or entries[0].file_size > METADATA_LIMIT:
                raise ValueError("missing or oversized wheel metadata")
            data = wheel.read(entries[0])
    elif key and hashlib.sha256(data).hexdigest() != key:
        raise ValueError("incorrect metadata hash")
    metadata = BytesParser().parsebytes(data, headersonly=True)
    if key:
        cache[key] = metadata
    return metadata


def release_metadata(versions, indexes, specifiers):
    trusted = [
        urlsplit(url).netloc.rsplit("@", 1)[-1] for url in indexes
        if urlsplit(url).scheme == "http"
    ]
    deadline = monotonic() + 30
    result = {}
    with PipSession(trusted_hosts=trusted, index_urls=indexes) as session:
        session.auth.prompting = False
        session.timeout = 10
        cache = {}
        for name, version in versions.items():
            links = set()
            for index in indexes:
                for link in project_links(session, index, name, deadline):
                    if not link.is_wheel:
                        continue
                    wheel, release, _, _ = parse_wheel_filename(link.filename)
                    if wheel == name and release == Version(version):
                        if link.is_file and urlsplit(index).scheme != "file":
                            raise ValueError("remote index lists local wheel")
                        links.add(link)
            if not links or len(links) > 256:
                raise ValueError("cannot establish release wheel metadata")
            requirements = set()
            for link in links:
                if monotonic() > deadline:
                    raise ValueError("wheel metadata timed out")
                metadata = wheel_metadata(session, link, cache, deadline)
                if (canonicalize_name(metadata["Name"]) != name
                        or Version(metadata["Version"]) != Version(version)):
                    raise ValueError("unexpected wheel metadata")
                if could_apply(specifiers, metadata["Requires-Python"] or ""):
                    requirements.update(metadata.get_all("Requires-Dist", []))
            result[name] = [Requirement(req) for req in sorted(requirements)]
    return result


def changed_pins(pins, baseline, target):
    changed = set()
    for raw, version in (baseline or {}).items():
        name = canonicalize_name(raw)
        if name != target and name in pins and (
            Version(pins[name]) != Version(version)
        ):
            changed.add(name)
    return changed


def plan(contents, target, candidate, indexes, _python,
         python_requirement=None, baseline=None):
    specifiers = python_requirement or []
    pins, parents, bounds, ambiguous = read_pins(contents, specifiers)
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
    metadata = release_metadata(updates, indexes, specifiers)
    for req in metadata[target]:
        name = canonicalize_name(req.name)
        if name == target or name not in pins or not applies(req, specifiers):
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
        metadata.update(release_metadata(versions, indexes, specifiers))
    for source, requirements in metadata.items():
        for req in requirements:
            name = canonicalize_name(req.name)
            if name not in pins or (
                source not in updates and name not in updates
            ):
                continue
            if not applies(req, specifiers):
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
    except (ValueError, KeyError, TypeError, OSError, BadZipFile,
            RequestException):
        return None
