#!/usr/bin/env python3
"""Tests for the Python half of a release. Run by `make lint`; needs no network,
no key and nothing outside a temporary folder."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).parent


def feed(*items: tuple[int, str]) -> str:
    entries = "".join(
        f"<item><title>{name}</title><sparkle:version>{build}</sparkle:version>"
        f'<enclosure url="https://example.invalid/{name}.zip"/></item>'
        for build, name in items
    )
    return (
        '<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
        f"<channel><title>Shelf</title>{entries}</channel></rss>"
    )


class ReleaseScripts(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)

    def write(self, name: str, text: str) -> str:
        path = self.folder / name
        path.write_text(text, encoding="utf-8")
        return str(path)

    def run_script(self, name: str, *arguments: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, str(HERE / name), *arguments], capture_output=True, text=True)

    def merge(self, old: str, new: str) -> tuple[int, str]:
        out = self.folder / "out.xml"
        done = self.run_script("appcast-merge.py", old, new, str(out))
        return done.returncode, out.read_text(encoding="utf-8") if out.exists() else ""

    def test_the_newest_comes_first_and_old_entries_keep_their_address(self) -> None:
        code, merged = self.merge(
            self.write("old.xml", feed((5, "a"), (4, "b"))), self.write("new.xml", feed((6, "c"))))
        self.assertEqual(code, 0)
        places = [merged.index(f"{name}.zip") for name in "cab"]
        self.assertEqual(places, sorted(places))

    def test_only_the_newest_three_stay(self) -> None:
        _, merged = self.merge(
            self.write("old.xml", feed((5, "a"), (4, "b"), (3, "d"))), self.write("new.xml", feed((6, "c"))))
        self.assertNotIn("d.zip", merged)

    def test_the_first_release_on_a_channel(self) -> None:
        code, merged = self.merge(str(self.folder / "none.xml"), self.write("new.xml", feed((1, "a"))))
        self.assertEqual(code, 0)
        self.assertIn("a.zip", merged)

    def test_a_published_build_number_is_not_replaced(self) -> None:
        code, merged = self.merge(
            self.write("old.xml", feed((5, "a"))), self.write("new.xml", feed((5, "other"))))
        self.assertNotEqual(code, 0)
        self.assertEqual(merged, "")

    def test_the_build_number_has_to_rise_over_both_feeds(self) -> None:
        stable = self.write("appcast.xml", feed((5, "a")))
        beta = self.write("appcast-beta.xml", feed((7, "b")))
        missing = str(self.folder / "none.xml")
        for build, wanted in (("5", 1), ("7", 1), ("8", 0), ("1.3", 1)):
            done = self.run_script("appcast-check-build.py", build, stable, beta, missing)
            self.assertEqual(done.returncode, wanted, f"build {build}: {done.stderr}")

    def test_the_notes_are_this_versions_own_in_one_language(self) -> None:
        notes = self.write(
            "notes.md",
            "## 1.3.0\n\n### Deutsch\n\nNeu & **gut**\n\n### English\n\nNew\n\n## 1.2.0\n\n### Deutsch\n\nAlt\n")
        done = self.run_script("changelog-notes.py", "1.3.0", notes, "--lang", "de")
        self.assertEqual(done.stdout.strip(), "<p>Neu &amp; <strong>gut</strong></p>")

    def test_a_version_or_a_language_without_notes_stops_the_release(self) -> None:
        notes = self.write("notes.md", "## 1.2.0\n\n### Deutsch\n\nAlt\n")
        self.assertEqual(self.run_script("changelog-notes.py", "1.3.0", notes).returncode, 1)
        self.assertEqual(self.run_script("changelog-notes.py", "1.2.0", notes).returncode, 1)


if __name__ == "__main__":
    unittest.main()
