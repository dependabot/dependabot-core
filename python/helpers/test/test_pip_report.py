import json

from lib.pip_report import pip_report_relationships

LINUX = {"sys_platform": "linux", "python_version": "3.12"}


def install(name, requires_dist=None, requested_extras=None):
    entry = {"metadata": {"name": name, "version": "1.0"}}
    if requires_dist is not None:
        entry["metadata"]["requires_dist"] = requires_dist
    if requested_extras is not None:
        entry["requested_extras"] = requested_extras
    return entry


def relationships(tmp_path, installs, environment=LINUX):
    report_path = tmp_path / "report.json"
    report_path.write_text(json.dumps({
        "version": "1",
        "install": installs,
        "environment": environment,
    }))
    return json.loads(pip_report_relationships(str(report_path)))["result"]


def test_links_installed_requirements(tmp_path):
    result = relationships(tmp_path, [
        install("requests", ["urllib3>=1.21", "idna<4,>=2.5"]),
        install("urllib3"),
        install("idna"),
    ])

    assert result == {
        "requests": ["idna", "urllib3"],
        "urllib3": [],
        "idna": [],
    }


def test_uses_canonical_names(tmp_path):
    result = relationships(tmp_path, [
        install("Flask", ["Jinja2>=3"]),
        install("jinja2", ["MarkupSafe"]),
        install("markupsafe"),
    ])

    assert result == {
        "flask": ["jinja2"],
        "jinja2": ["markupsafe"],
        "markupsafe": [],
    }


def test_skips_requirements_pip_did_not_install(tmp_path):
    result = relationships(tmp_path, [
        install("a", ["b", "not-installed"]),
        install("b"),
    ])

    assert result["a"] == ["b"]


def test_skips_requirements_whose_markers_do_not_match(tmp_path):
    result = relationships(tmp_path, [
        install("a", [
            'b; sys_platform == "linux"',
            'c; sys_platform == "win32"',
        ]),
        install("b"),
        install("c"),
    ])

    assert result["a"] == ["b"]


def test_skips_extras_that_were_not_requested(tmp_path):
    result = relationships(tmp_path, [
        install("a", ['b; extra == "socks"']),
        install("b"),
    ])

    assert result["a"] == []


def test_follows_requested_extras(tmp_path):
    result = relationships(tmp_path, [
        install("a", ['b; extra == "socks"'], requested_extras=["Socks"]),
        install("b"),
    ])

    assert result["a"] == ["b"]


def test_propagates_extras_to_children(tmp_path):
    result = relationships(tmp_path, [
        install("a", ["b[fast]"]),
        install("b", ['c; extra == "fast"']),
        install("c"),
    ])

    assert result["b"] == ["c"]


def test_follows_extras_a_package_requests_of_itself(tmp_path):
    result = relationships(tmp_path, [
        install("a", ['a[socks]; extra == "all"', 'b; extra == "socks"'],
                requested_extras=["all"]),
        install("b"),
    ])

    assert result["a"] == ["b"]


def test_ignores_invalid_requirements(tmp_path):
    result = relationships(tmp_path, [
        install("a", ["not a requirement ===", "b"]),
        install("b"),
    ])

    assert result["a"] == ["b"]
