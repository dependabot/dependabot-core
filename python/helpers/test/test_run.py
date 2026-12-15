import json
import os
import subprocess
import sys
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
                "Requires-Dist: typing-extensions>=4.14;\n python_version < '3.13'\n",
            )

        result = run_helper("read_distribution_requirements", [str(wheel), True])

        assert result["result"] == [
            "pydantic-core==2.50.5",
            "typing-extensions>=4.14; python_version < '3.13'",
        ]
