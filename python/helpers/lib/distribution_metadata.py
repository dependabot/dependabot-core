import gzip
import re
import tarfile
from email.parser import BytesHeaderParser
from io import BytesIO
from itertools import chain
from zipfile import BadZipFile, ZipFile

from packaging.tags import compatible_tags, cpython_tags
from packaging.specifiers import InvalidSpecifier, SpecifierSet
from packaging.utils import InvalidWheelFilename, parse_wheel_filename
from packaging.version import InvalidVersion, Version

MAX_METADATA_BYTES = 1024 * 1024
MAX_SOURCE_BYTES = 32 * 1024 * 1024


def compatible_distribution_indexes(filenames, python_version):
    version = Version(python_version).release[:2]
    tags = chain(
        cpython_tags(version, platforms=["any"]),
        compatible_tags(version, platforms=["any"]),
    )
    supported = {(tag.interpreter, tag.abi) for tag in tags}

    indexes = []
    for index, filename in enumerate(filenames):
        if not filename.endswith(".whl"):
            indexes.append(index)
            continue
        try:
            wheel_tags = parse_wheel_filename(filename)[-1]
        except InvalidWheelFilename:
            continue
        if any((tag.interpreter, tag.abi) in supported for tag in wheel_tags):
            indexes.append(index)
    return indexes


def read_distribution_requirements(path, filename, sidecar, python_version):
    source = not filename.endswith(".whl")
    try:
        if sidecar:
            with open(path, "rb") as metadata:
                return parse_requirements(
                    metadata, source=source, python_version=python_version
                )
        if filename.endswith(".tar.gz"):
            return read_source_tarball(path, python_version)

        pattern = r"[^/]+/PKG-INFO" if source else r"[^/]+\.dist-info/METADATA"
        with ZipFile(path) as archive:
            entries = [
                entry
                for entry in archive.infolist()
                if re.fullmatch(pattern, entry.filename)
            ]
            if len(entries) != 1 or entries[0].file_size > MAX_METADATA_BYTES:
                return None
            with archive.open(entries[0]) as metadata:
                return parse_requirements(
                    metadata, source=source, python_version=python_version
                )
    except (
        OSError,
        EOFError,
        BadZipFile,
        tarfile.TarError,
        RuntimeError,
        NotImplementedError,
        InvalidVersion,
        InvalidSpecifier,
    ):
        return None


def read_source_tarball(path, python_version):
    with gzip.open(path, "rb") as compressed:
        contents = compressed.read(MAX_SOURCE_BYTES + 1)
    if len(contents) > MAX_SOURCE_BYTES:
        return None

    with tarfile.open(fileobj=BytesIO(contents), mode="r:") as archive:
        entries = [
            entry
            for entry in archive
            if entry.isfile() and re.fullmatch(r"[^/]+/PKG-INFO", entry.name)
        ]
        if len(entries) != 1 or entries[0].size > MAX_METADATA_BYTES:
            return None
        with archive.extractfile(entries[0]) as metadata:
            return parse_requirements(
                metadata, source=True, python_version=python_version
            )


def parse_requirements(metadata, *, source, python_version):
    raw = metadata.read(MAX_METADATA_BYTES + 1)
    if len(raw) > MAX_METADATA_BYTES:
        return None

    headers = BytesHeaderParser().parsebytes(raw)
    if (
        headers.defects
        or not headers["Metadata-Version"]
        or not headers["Name"]
        or not headers["Version"]
    ):
        return None

    requires_python = headers["Requires-Python"]
    if requires_python and not SpecifierSet(requires_python).contains(
        python_version, prereleases=True
    ):
        return None

    # PEP 643 only guarantees that non-dynamic sdist metadata is preserved
    # by wheels from version 2.2 onward.
    if source and Version(headers["Metadata-Version"]) < Version("2.2"):
        return None
    if source and any(
        field.strip().lower() == "requires-dist"
        for field in headers.get_all("Dynamic", [])
    ):
        return None

    return [
        re.sub(r"\r?\n[ \t]+", " ", requirement)
        for requirement in headers.get_all("Requires-Dist", [])
    ]
