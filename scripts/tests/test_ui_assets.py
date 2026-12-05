import json
import re
import subprocess
import sys
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
RESOURCES_DIR = REPO / "apps" / "xVolumeApp" / "Resources"
ICON_SCRIPT = REPO / "scripts" / "build-app-icons.py"
FORMAT_RE = re.compile(r"%(?:\d+\$)?(?:ll|l)?[@duf]|%\.\d+f")


def load_strings(path: Path) -> dict[str, str]:
    raw = subprocess.check_output(
        ["plutil", "-convert", "json", "-o", "-", str(path)],
        text=True,
    )
    data = json.loads(raw)
    if not isinstance(data, dict):
        raise AssertionError(f"{path} did not parse to a strings dictionary")
    return {str(k): str(v) for k, v in data.items()}


def format_signature(value: str) -> list[str]:
    tokens = FORMAT_RE.findall(value)
    return sorted(re.sub(r"%\d+\$", "%", tok) for tok in tokens)


class UIAssetsAndLocalizationTests(unittest.TestCase):
    def test_lproj_bundles_lint_and_match_keys_and_placeholders(self) -> None:
        en_path = RESOURCES_DIR / "en.lproj" / "Localizable.strings"
        zh_path = RESOURCES_DIR / "zh-Hans.lproj" / "Localizable.strings"
        self.assertTrue(en_path.is_file(), f"Missing {en_path}")
        self.assertTrue(zh_path.is_file(), f"Missing {zh_path}")

        for p in (en_path, zh_path):
            subprocess.run(["plutil", "-lint", str(p)], check=True, stdout=subprocess.DEVNULL)

        en = load_strings(en_path)
        zh = load_strings(zh_path)
        self.assertGreaterEqual(len(en), 150, "Expected comprehensive bilingual catalog")
        self.assertEqual(
            set(en.keys()),
            set(zh.keys()),
            f"Key mismatch: en-zh={set(en) - set(zh)}, zh-en={set(zh) - set(en)}",
        )
        for key in sorted(en.keys()):
            self.assertTrue(en[key].strip(), f"Empty en value for key {key}")
            self.assertTrue(zh[key].strip(), f"Empty zh-Hans value for key {key}")
            self.assertEqual(
                format_signature(en[key]),
                format_signature(zh[key]),
                f"Format placeholder mismatch for key {key}: en={en[key]!r}, zh={zh[key]!r}",
            )

    def test_app_icons_are_synced_1024_rgba_squircles(self) -> None:
        subprocess.run([sys.executable, str(ICON_SCRIPT), "--verify"], check=True)


if __name__ == "__main__":
    unittest.main()
