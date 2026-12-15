import re
from email.parser import BytesHeaderParser
from zipfile import BadZipFile, ZipFile


MAX_METADATA_BYTES = 1024 * 1024


def read_distribution_requirements(path, wheel):
    try:
        if wheel:
            with ZipFile(path) as archive:
                entries = [
                    entry for entry in archive.infolist()
                    if re.fullmatch(r"[^/]+\.dist-info/METADATA", entry.filename)
                ]
                if len(entries) != 1 or entries[0].file_size > MAX_METADATA_BYTES:
                    return None
                with archive.open(entries[0]) as metadata:
                    return parse_requirements(metadata)

        with open(path, "rb") as metadata:
            return parse_requirements(metadata)
    except (OSError, BadZipFile, RuntimeError, NotImplementedError):
        return None


def parse_requirements(metadata):
    raw = metadata.read(MAX_METADATA_BYTES + 1)
    if len(raw) > MAX_METADATA_BYTES:
        return None

    headers = BytesHeaderParser().parsebytes(raw)
    if headers.defects or not headers["Metadata-Version"] or not headers["Name"] or not headers["Version"]:
        return None

    if any(field.lower() == "requires-dist" for field in headers.get_all("Dynamic", [])):
        return None

    return [re.sub(r"\r?\n[ \t]+", " ", requirement) for requirement in headers.get_all("Requires-Dist", [])]
