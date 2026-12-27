#!/usr/bin/env python3
"""Refuses a build number the update feeds already know, or have passed.

Sparkle compares <sparkle:version>, the build number, and nothing else. A
release that goes out under the previous number replaces that release's entry
in the feed and is offered to nobody who already has it; one under a lower
number is never offered at all. Both look like a published release.

Usage: appcast-check-build.py <build number> <appcast.xml>...
A feed that is not there yet counts as empty. Exits 1 with the reason.
"""

import sys
import xml.etree.ElementTree as ET
from pathlib import Path

VERSION = "{http://www.andymatuschak.org/xml-namespaces/sparkle}version"


def newest_build(feed: Path) -> int:
    if not feed.exists():
        return 0
    return max((int(node.text or 0) for node in ET.parse(feed).iter(VERSION)), default=0)


def main() -> int:
    build, feeds = sys.argv[1], [Path(argument) for argument in sys.argv[2:]]
    if not build.isdigit():
        print(f"appcast-check-build: “{build}” is not a whole number", file=sys.stderr)
        return 1
    newest = max((newest_build(feed) for feed in feeds), default=0)
    if int(build) <= newest:
        print(
            f"appcast-check-build: build {build} is not above {newest}, the newest one published – "
            "raise CURRENT_PROJECT_VERSION in project.yml",
            file=sys.stderr,
        )
        return 1
    print(f"build {build} is above the newest published one ({newest})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
