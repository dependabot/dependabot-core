import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
from zipfile import ZipFile

from packaging.requirements import Requirement

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lib.constraint_edges import (  # noqa: E402
    resolve,
)


PINS = """pydantic==2.13.5
pydantic_core==2.46.5
    # via
    #   pydantic
    #   another
another==1
unrelated==1
"""

RELEASES = {
    ("pydantic", "2.13.5"): ["pydantic-core==2.46.5"],
    ("pydantic", "2.14.4"): ["pydantic-core==2.50.5"],
    ("another", "1"): [
        "pydantic-core!=2.50.*; python_full_version < '3.11.1'"
    ],
}


def fake_metadata(releases):
    def metadata(versions, indexes, python):
        assert "unrelated" not in versions
        return {
            name: [Requirement(r) for r in releases.get((name, version), [])]
            for name, version in versions.items()
        }
    return metadata


metadata = fake_metadata(RELEASES)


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
    assert resolve(
        [PINS], "pydantic", "2.14.4", [], "3.12.1", [">=3.12"]
    ) == {"pydantic-core": ["2.46.5", "2.50.5"]}
    assert resolve([PINS], "pydantic", "2.14.4", [], "3.11.0") is None


@patch("lib.constraint_edges.release_metadata", metadata)
def test_markers_are_checked_across_the_declared_python_range():
    # 3.11.0 is supported by the project, so the guarded edge applies even
    # when the updater runs on a later interpreter.
    assert resolve(
        [PINS], "pydantic", "2.14.4", [], "3.12.1", [">=3.11"]
    ) is None
    assert resolve(
        [PINS], "pydantic", "2.14.4", [], "3.12.1", ["==3.12.*"]
    ) == {"pydantic-core": ["2.46.5", "2.50.5"]}


@patch("lib.constraint_edges.release_metadata", fake_metadata({
    ("parent", "1.0"): ["child==1.0; python_version >= '3.12'"],
}))
def test_marker_for_another_supported_python_blocks_the_child():
    files = ["parent==1.0\nchild==1.0\n    # via parent\n"]
    args = (files, "child", "2.0", [], "3.10.0")
    assert resolve(*args, [">=3.10"]) is None
    assert resolve(*args, ["==3.10.*"]) == {}


@patch("lib.constraint_edges.release_metadata", metadata)
def test_conflicting_pins_from_other_roots_only_block_involved_packages():
    other_root = "pydantic_core==2.40.0\nunrelated==2\n"
    assert resolve(
        [PINS, other_root], "pydantic", "2.14.4", [], "3.12.1", [">=3.12"]
    ) is None
    assert resolve(
        [PINS, "unrelated==2\n"], "pydantic", "2.14.4", [], "3.12.1",
        [">=3.12"],
    ) == {"pydantic-core": ["2.46.5", "2.50.5"]}


@patch("lib.constraint_edges.release_metadata", metadata)
def test_split_constraints_and_inline_annotation():
    files = ["pydantic==2.13.5", "pydantic-core===2.46.5  # via pydantic"]
    assert resolve(files, "pydantic-core", "2.49.0", [], "3.12.1") is None


@patch("lib.constraint_edges.release_metadata", metadata)
def test_hashed_constraints_with_crlf_line_endings():
    files = [
        "pydantic==2.13.5 \\\r\n    --hash=sha256:aa\r\n"
        "pydantic-core==2.46.5 \\\r\n    --hash=sha256:bb\r\n"
        "    # via pydantic\r\n"
    ]
    assert resolve(files, "pydantic-core", "2.49.0", [], "3.12.1") is None


@patch("lib.constraint_edges.release_metadata", fake_metadata({
    ("parent", "2.0"): ["child<2"],
}))
def test_pins_changed_earlier_in_the_group_are_revalidated():
    # The parent moved without updating the child's "# via" annotations.
    files = ["parent==2.0\nchild==1.0\n"]
    args = (files, "child", "2.0", [], "3.12.1")
    assert resolve(*args) == {}
    assert resolve(*args, None, {"parent": "1.0", "child": "1.0"}) is None


@patch(
    "lib.constraint_edges.release_metadata",
    lambda versions, indexes, python: {
        name: [Requirement(
            "child @ https://example.test/child-1.0-py3-none-any.whl"
        )] if name == "parent" else []
        for name in versions
    },
)
def test_direct_url_requirement_blocks_child_pin_update():
    files = ["parent==1.0\n", "child==1.0 # via parent"]
    assert resolve(files, "child", "2.0", [], "3.12.1") is None


def write_wheel(root, name, tag, requires=""):
    project = root / name
    project.mkdir(exist_ok=True)
    wheel = project / f"{name}-2.0-{tag}.whl"
    with ZipFile(wheel, "w") as archive:
        archive.writestr(
            f"{name}-2.0.dist-info/METADATA",
            f"Metadata-Version: 2.1\nName: {name}\nVersion: 2.0\n{requires}",
        )
        archive.writestr(
            f"{name}-2.0.dist-info/WHEEL",
            f"Wheel-Version: 1.0\nTag: {tag}\n",
        )
    links = "".join(
        f'<a href="{path.name}">{path.name}</a>\n'
        for path in sorted(project.glob("*.whl"))
    )
    (project / "index.html").write_text(links)


def test_pip_reads_wheel_metadata_from_replacement_index():
    with TemporaryDirectory() as directory:
        root = Path(directory)
        write_wheel(
            root, "parent", "py3-none-any", "Requires-Dist: child==2.0\n"
        )
        write_wheel(root, "child", "py3-none-any")
        files = ["parent==1.0\nchild==1.0\n  # via parent"]
        assert resolve(
            files, "parent", "2.0", [root.as_uri()], "3.12.1"
        ) == {"child": ["1.0", "2.0"]}


def test_platform_wheels_with_different_requirements_are_checked():
    with TemporaryDirectory() as directory:
        root = Path(directory)
        write_wheel(root, "parent", "py3-none-manylinux_2_17_x86_64")
        write_wheel(
            root, "parent", "py3-none-win_amd64", "Requires-Dist: child==2.0\n"
        )
        write_wheel(root, "child", "py3-none-any")
        files = ["parent==1.0\nchild==1.0\n  # via parent"]
        assert resolve(
            files, "parent", "2.0", [root.as_uri()], "3.12.1"
        ) == {"child": ["1.0", "2.0"]}


def test_missing_wheel_metadata_fails_closed():
    with TemporaryDirectory() as directory:
        root = Path(directory)
        project = root / "parent"
        project.mkdir()
        (project / "index.html").write_text(
            '<a href="parent-2.0.tar.gz">parent-2.0.tar.gz</a>'
        )

        assert resolve(
            ["parent==1.0\nchild==1.0 # via parent"],
            "parent",
            "2.0",
            [root.as_uri()],
            "3.12.1",
        ) is None
