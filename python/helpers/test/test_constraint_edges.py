import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
from zipfile import ZipFile

from packaging.requirements import Requirement

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lib.constraint_edges import resolve  # noqa: E402


PINS = """pydantic==2.13.5
pydantic_core==2.46.5
    # via
    #   pydantic
    #   another
another==1
unrelated==1
"""


def metadata(versions, indexes, python):
    assert "unrelated" not in versions
    releases = {
        ("pydantic", "2.13.5"): ["pydantic-core==2.46.5"],
        ("pydantic", "2.14.4"): ["pydantic-core==2.50.5"],
        ("another", "1"): ["pydantic-core!=2.50.*; python_full_version < '3.11.1'"],
    }
    return {name: [Requirement(r) for r in releases.get((name, version), [])]
            for name, version in versions.items()}


@patch("lib.constraint_edges.release_metadata", metadata)
def test_child_cannot_move_alone():
    assert resolve([PINS], "pydantic-core", "2.49.0", [], "3.12.1") is None


def test_unrelated_pin_keeps_other_bounds_without_fetching_metadata():
    files = [PINS + "standalone==1.0,<2\n"]
    with patch("lib.constraint_edges.release_metadata") as fetch:
        assert resolve(files, "standalone", "1.1", [], "3.12.1") == {}
        assert resolve(files, "standalone", "2.0", [], "3.12.1") is None
        fetch.assert_not_called()


@patch("lib.constraint_edges.release_metadata", metadata)
def test_group_plan_checks_other_parents():
    assert resolve([PINS], "pydantic", "2.14.4", [], "3.12.1") == {
        "pydantic-core": ["2.46.5", "2.50.5"]
    }
    assert resolve([PINS], "pydantic", "2.14.4", [], "3.11.0") is None


@patch("lib.constraint_edges.release_metadata", metadata)
def test_split_constraints_and_inline_annotation():
    files = ["pydantic==2.13.5", "pydantic-core===2.46.5  # via pydantic"]
    assert resolve(files, "pydantic-core", "2.49.0", [], "3.12.1") is None


@patch(
    "lib.constraint_edges.release_metadata",
    lambda versions, indexes, python: {
        name: [Requirement("child @ https://example.test/child-1.0-py3-none-any.whl")]
        if name == "parent" else []
        for name in versions
    },
)
def test_direct_url_requirement_blocks_child_pin_update():
    files = ["parent==1.0\n", "child==1.0 # via parent"]
    assert resolve(files, "child", "2.0", [], "3.12.1") is None


def test_pip_reads_wheel_metadata_from_replacement_index():
    with TemporaryDirectory() as directory:
        root = Path(directory)
        for name, requires in (("parent", "Requires-Dist: child==2.0\n"), ("child", "")):
            project = root / name
            project.mkdir()
            wheel = project / f"{name}-2.0-py3-none-any.whl"
            with ZipFile(wheel, "w") as archive:
                archive.writestr(f"{name}-2.0.dist-info/METADATA",
                                 f"Metadata-Version: 2.1\nName: {name}\nVersion: 2.0\n{requires}")
                archive.writestr(f"{name}-2.0.dist-info/WHEEL", "Wheel-Version: 1.0\nTag: py3-none-any\n")
            (project / "index.html").write_text(f'<a href="{wheel.name}">{wheel.name}</a>')
        files = ["parent==1.0\nchild==1.0\n  # via parent"]
        assert resolve(files, "parent", "2.0", [root.as_uri()], "3.12.1") == {"child": ["1.0", "2.0"]}
