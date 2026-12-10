import json
import re
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from lib import parser


class Pep735GroupLookupTest(unittest.TestCase):
    def test_normalizes_group_names_linearly_for_a_manifest(self):
        group_count = 30
        dependency_groups = "\n".join(
            f'group_{index} = ["package-{index}>=1.0"]'
            for index in range(group_count)
        )
        content = (
            '[project]\nname = "service"\nversion = "0.1.0"\n'
            f"[dependency-groups]\n{dependency_groups}\n"
        )
        original_sub = re.sub
        normalized_group_calls = 0

        def count_group_normalizations(pattern, *args, **kwargs):
            nonlocal normalized_group_calls
            if pattern == r"[-_.]+":
                normalized_group_calls += 1
            return original_sub(pattern, *args, **kwargs)

        with tempfile.TemporaryDirectory() as directory:
            pyproject = Path(directory) / "pyproject.toml"
            pyproject.write_text(content)

            with patch.object(parser.re, "sub", side_effect=count_group_normalizations):
                result = json.loads(parser.parse_pep621_pep735_dependencies(str(pyproject)))

        self.assertEqual(len(result["result"]), group_count)
        self.assertLessEqual(normalized_group_calls, 2 * group_count)


if __name__ == "__main__":
    unittest.main()
