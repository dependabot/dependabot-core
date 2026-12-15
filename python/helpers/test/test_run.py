import json
import os
import subprocess
import sys
import tarfile
from io import BytesIO
from zipfile import ZipFile

FIXTURES = os.path.join(os.path.dirname(__file__), "fixtures")
HELPERS_DIR = os.path.join(os.path.dirname(__file__), os.pardir)
RUN_PY = os.path.join(HELPERS_DIR, "run.py")


def run_helper(function, args):
    input_json = json.dumps({"function": function, "args": args})
    result = subprocess.run(
        [sys.executable, RUN_PY],
        input=input_json,
        capture_output=True,
        text=True,
        cwd=HELPERS_DIR,
    )
    assert result.returncode == 0, (
        f"run.py failed: {result.stderr}"
    )
    return json.loads(result.stdout)


class TestRunRouting:
    def test_parse_pep621_routing(self):
        fixture = os.path.join(FIXTURES, "pep621_dependencies.toml")
        result = run_helper("parse_pep621_pep735_dependencies", [fixture])

        assert "result" in result
        names = {d["name"] for d in result["result"]}
        assert "requests" in names

    def test_parse_setup_routing(self):
        fixture_dir = os.path.join(FIXTURES, "setup_py")
        result = run_helper("parse_setup", [fixture_dir])

        assert "result" in result
        names = {d["name"] for d in result["result"]}
        assert "requests" in names

    def test_parse_requirements_routing(self):
        fixture_dir = os.path.join(FIXTURES, "requirements")
        result = run_helper("parse_requirements", [fixture_dir])

        assert "result" in result
        names = {d["name"] for d in result["result"]}
        assert "requests" in names

    def test_reads_requirements_from_wheel_metadata(self, tmp_path):
        wheel = tmp_path / "pydantic-2.14.4-py3-none-any.whl"
        with ZipFile(wheel, "w") as archive:
            archive.writestr(
                "pydantic-2.14.4.dist-info/METADATA",
                "Metadata-Version: 2.1\nName: pydantic\nVersion: 2.14.4\n"
                "Requires-Dist: pydantic-core==2.50.5\n"
                "Requires-Dist: typing-extensions>=4.14;\n"
                " python_version < '3.13'\n",
            )

        result = run_helper(
            "read_distribution_requirements",
            [str(wheel), wheel.name, False, "3.12.3"],
        )

        assert result["result"] == [
            "pydantic-core==2.50.5",
            "typing-extensions>=4.14; python_version < '3.13'",
        ]

    def test_does_not_use_nonstatic_source_metadata(self, tmp_path):
        source = tmp_path / "pydantic-2.14.4.tar.gz"
        cases = [("2.1", ""), ("2.2", "Dynamic: Requires-Dist\n")]
        for version, fields in cases:
            metadata = (
                f"Metadata-Version: {version}\nName: pydantic\n"
                f"Version: 2.14.4\n{fields}"
            ).encode()
            with tarfile.open(source, "w:gz") as archive:
                entry = tarfile.TarInfo("pydantic-2.14.4/PKG-INFO")
                entry.size = len(metadata)
                archive.addfile(entry, BytesIO(metadata))

            result = run_helper(
                "read_distribution_requirements",
                [str(source), source.name, False, "3.12.3"],
            )
            assert result["result"] is None

    def test_uses_wheel_metadata_marked_dynamic(self, tmp_path):
        wheel = tmp_path / "pydantic-2.14.4-py3-none-any.whl"
        with ZipFile(wheel, "w") as archive:
            archive.writestr(
                "pydantic-2.14.4.dist-info/METADATA",
                "Metadata-Version: 2.2\nName: pydantic\nVersion: 2.14.4\n"
                "Dynamic: Requires-Dist\n"
                "Requires-Dist: pydantic-core==2.50.5\n",
            )

        result = run_helper(
            "read_distribution_requirements",
            [str(wheel), wheel.name, False, "3.12.3"],
        )

        assert result["result"] == ["pydantic-core==2.50.5"]
