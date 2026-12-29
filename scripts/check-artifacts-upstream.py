#!/usr/bin/env python3
"""Keep the resources artifact tag in artifacts.yml on the latest upstream release.

Reads the upstream GNOME release index (download.gnome.org/sources/resources/
cache.json), takes the newest stable release (the plain <major>.<minor> form;
beta, rc and alpha suffixes are skipped) and compares it with the tag of the
"resources" component in artifacts.yml, parsed with the same indent rules
scripts/ci-build.sh uses.

Without --apply the script only reports and writes its facts to GITHUB_OUTPUT.
With --apply it rewrites that one tag line and prints the subject line of the
bump commit. The caller checks that the registry already carries the image
(`docker manifest inspect <registry>/resources:<version>`) *before* calling
--apply: a tag no image carries would break the next image build, so a bump is
only ever proposed for a published artifact.

Usage:
  check-artifacts-upstream.py [--artifacts PATH] [--index URL|PATH] [--apply]

Exit status:
  0  up to date, or a bump was applied
  2  the index is unreachable or shaped differently, or artifacts.yml has no
     resources tag -- the script does not guess in either case; the failing
     condition is named on stderr

GITHUB_OUTPUT keys (written when that variable names a file):
  version         newest upstream stable release
  changed         true when artifacts.yml is behind it
  branch          bump branch name (bump/resources-<version>)
  commit_message  subject line of the bump commit
"""

import argparse
import json
import os
import re
import sys
import urllib.request
from pathlib import Path

DEFAULT_INDEX = "https://download.gnome.org/sources/resources/cache.json"
STABLE = re.compile(r"^\d+\.\d+$")
ROOT = Path(__file__).resolve().parent.parent


def fail(message):
    """Report a condition the script refuses to guess around and exit 2."""
    print(message, file=sys.stderr)
    sys.exit(2)


def latest_stable(index):
    """Newest stable release named in the upstream index."""
    if index.startswith(("http://", "https://")):
        try:
            with urllib.request.urlopen(index, timeout=30) as response:
                doc = json.load(response)
        except OSError as err:
            fail(f"FATAL: cannot read the release index {index}: {err}")
    else:
        try:
            doc = json.loads(Path(index).read_text())
        except OSError as err:
            fail(f"FATAL: cannot read the release index {index}: {err}")

    try:
        names = doc[2]["resources"]
    except (IndexError, KeyError, TypeError):
        fail(f"FATAL: unexpected release index shape in {index}")
    versions = [v for v in names if isinstance(v, str) and STABLE.match(v)]
    if not versions:
        fail(f"FATAL: no stable release in {index}")
    return max(versions, key=lambda v: tuple(int(part) for part in v.split(".")))


def resources_tag(path):
    """Value of the resources component's tag line, or None when it is absent."""
    cur = None
    for raw in path.read_text().splitlines():
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        if not raw[0].isspace():
            cur = None
            continue
        indent = len(raw) - len(raw.lstrip())
        if indent == 2:
            cur = s.rstrip(":")
        elif indent == 4 and cur == "resources" and s.startswith("tag:"):
            return re.split(r"\s+#", s, maxsplit=1)[0].partition(":")[2].strip()
    return None


def bump_tag(path, version):
    """Rewrite the resources component's tag line, keeping any inline comment."""
    lines = path.read_text().splitlines(keepends=True)
    cur = None
    for i, raw in enumerate(lines):
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        if not raw[0].isspace():
            cur = None
            continue
        indent = len(raw) - len(raw.lstrip())
        if indent == 2:
            cur = s.rstrip(":")
        elif indent == 4 and cur == "resources" and s.startswith("tag:"):
            match = re.match(r"^(\s*tag:\s*)(\S+)(.*\n?)$", raw)
            if not match:
                fail(f"FATAL: cannot parse the resources tag line in {path}")
            lines[i] = f"{match.group(1)}{version}{match.group(3)}"
            path.write_text("".join(lines))
            return
    fail(f"FATAL: no resources tag line to rewrite in {path}")


def emit(key, value):
    target = os.environ.get("GITHUB_OUTPUT")
    if target:
        with open(target, "a") as out:
            out.write(f"{key}={value}\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--artifacts", default=str(ROOT / "artifacts.yml"),
                        help="manifest to read and, with --apply, to rewrite")
    parser.add_argument("--index", default=DEFAULT_INDEX,
                        help="upstream release index (URL or local path)")
    parser.add_argument("--apply", action="store_true",
                        help="rewrite the tag line instead of only reporting")
    args = parser.parse_args()

    artifacts = Path(args.artifacts)
    if not artifacts.is_file():
        fail(f"FATAL: artifacts manifest not found at {artifacts}")

    version = latest_stable(args.index)
    current = resources_tag(artifacts)
    if current is None:
        fail(f"FATAL: no resources component with a tag in {artifacts}")

    branch = f"bump/resources-{version}"
    commit_message = f"chore: update resources artifact to {version}"
    emit("version", version)
    emit("branch", branch)
    emit("commit_message", commit_message)

    if current == version:
        print(f"resources artifact is at {version}, the latest upstream release; nothing to do")
        emit("changed", "false")
        return

    if not args.apply:
        print(f"resources artifact is at {current}, upstream released {version}; run --apply to bump it")
        emit("changed", "true")
        return

    bump_tag(artifacts, version)
    emit("changed", "true")
    print(f"resources artifact bumped {current} -> {version} in {artifacts}")
    print(f"commit message: {commit_message}")


if __name__ == "__main__":
    main()
