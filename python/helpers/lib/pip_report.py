import json

from packaging.requirements import InvalidRequirement, Requirement
from packaging.utils import canonicalize_name


def pip_report_relationships(report_path):
    """Map each package pip would install to the installed packages it
    depends on.

    pip's report lists each package's declared requirements but not which of
    them apply, so markers are evaluated against the report's environment
    with the extras each package was installed with.
    """
    with open(report_path) as file:
        report = json.load(file)

    environment = report.get("environment") or {}
    installs = {
        canonicalize_name(entry["metadata"]["name"]): entry
        for entry in report["install"]
    }
    extras = {
        name: _canonical_extras(entry.get("requested_extras"))
        for name, entry in installs.items()
    }
    children = {name: set() for name in installs}

    # An extra activated on a package can activate extras on its children,
    # so repeat until no new extras appear.
    changed = True
    while changed:
        changed = False
        for name, entry in installs.items():
            for child, child_extras in _active_requirements(
                entry, extras[name], environment
            ):
                if child not in installs:
                    continue
                if child != name:
                    children[name].add(child)
                if not child_extras <= extras[child]:
                    extras[child] |= child_extras
                    changed = True

    return json.dumps({
        "result": {name: sorted(deps) for name, deps in children.items()}
    })


def _active_requirements(entry, extras, environment):
    for requirement_string in entry["metadata"].get("requires_dist") or []:
        try:
            requirement = Requirement(requirement_string)
        except InvalidRequirement:
            continue

        if requirement.marker is not None and not any(
            requirement.marker.evaluate({**environment, "extra": extra})
            for extra in ["", *sorted(extras)]
        ):
            continue

        yield (
            canonicalize_name(requirement.name),
            _canonical_extras(requirement.extras),
        )


def _canonical_extras(extras):
    return {canonicalize_name(extra) for extra in extras or []}
