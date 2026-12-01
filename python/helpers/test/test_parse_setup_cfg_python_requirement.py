import json
import os
import sys

import pytest

sys.path.insert(
    0, os.path.join(os.path.dirname(__file__), os.pardir, "lib")
)

from parser import parse_setup_cfg_python_requirement  # noqa: E402


@pytest.mark.parametrize(
    "content, expected",
    [
        ("[options]\npython_requires = >=3.11,<3.12\n", ">=3.11,<3.12"),
        ("[options]\npython_requires = >=3.11,\n    <3.12\n", ">=3.11, <3.12"),
        ("[options]\npython_requires =\n    >=3.11,<3.12\n", ">=3.11,<3.12"),
        ("[options]\ninstall_requires =\n    python_requires==3.11\n", None),
        (
            "[options]\n"
            "install_requires = django\n"
            "  python_requires = >=3.11\n",
            None,
        ),
        ("[options]\npython_requires = 3.11\n", None),
        ("[options]\npython_requires = invalid\n", None),
        ("[options]\npython_requires =\n", None),
        ("[options]\n# python_requires = >=3.11\n", None),
        ("[metadata]\npython_requires = >=3.11\n", None),
        ("[options]\n  Python_Requires : >=3.11, <3.12 \r\n", ">=3.11, <3.12"),
        ("[DEFAULT]\npython_requires = >=3.11\n[options]\n", ">=3.11"),
        (
            "[DEFAULT]\n"
            "minimum = 3.11\n"
            "[options]\n"
            "python_requires = >=%(minimum)s\n",
            ">=3.11",
        ),
        ("[options]\npython_requires = >=%(missing)s\n", None),
        (
            "[options]\n"
            "python_requires = >=3.11\n"
            "python_requires = <3.12\n",
            None,
        ),
        ("not a config\n", None),
    ],
)
def test_parse_setup_cfg_python_requirement(content, expected):
    result = json.loads(parse_setup_cfg_python_requirement(content))
    assert result["result"] == expected
