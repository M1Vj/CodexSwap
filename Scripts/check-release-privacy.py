#!/usr/bin/env python3
"""Reject new private identifiers in paths and text eligible for publication."""

import hashlib
import os
import re
import subprocess
import sys
from collections import Counter
from pathlib import Path


# Fingerprint the markers so this check can run in public CI.
MARKERS = (
    (re.compile(rb"(?=([a-z]{10}))"), "a065c5c234a954dbafe4114e14329239ba077e1a5262eb83a1598ab1f75b340b"),
    (re.compile(rb"(?=([0-9]{5}))"), "25e99c2cbdacea974e7916f951c572aff3881fe5b7ec51b7da1f7b6c7e3e151a"),
    (re.compile(rb"(?=([a-z]{6}\.[a-z]{3}))"), "216909a7378ab0fe8ef776e582ca54a6e12b348d0d4ac4daac13cc2028f806a5"),
)

# Existing matches in e2bef04, bound to their paths and full lines.
BASELINE = {
    "a9f78e4957771c2e921038f006887a4c6f9642284af49638854ab70b0cde26ac": 1,
    "0e36fce78babe50bc3fad15af31c1eae65fc00e45971b690502fb207c4bc8745": 1,
    "7ff28251166981587961c7f51c357b079d937fbbca3772a4d3486d64adbdc551": 1,
    "0b552d57141c39a20f5ef2f9606265399498edf1e9cd455a50c70704fb0d24ff": 1,
    "6df9e762d0e7653d637b8cdc2a902e4737d05a99ba6d576b7ba4d4363d0d94d2": 1,
    "db25e56bbd520ae278f5754d8a6a711ec6b5ec2c6f0a91bbf37fb08196c75186": 2,
    "edaf6a9e9f95531606ed787ec354cdb4a8d3027bb8936d671db4a86bdd69de8f": 2,
    "60b9aa89cdc90fa173b04b9c966601cb7b736b1d1067f0e715e8ede76b88f127": 1,
    "0423c67bf68b24be7c308e246ced0157e0f538a4bf011ce60110c84e86cc201d": 1,
    "f91d22bb2621ed7a593a43af1aea68a67ceb39dd7365f5bbdd976d385f90b824": 1,
    "34fb13f3f116144fa9da3d0c43e3a336e26d4ba3057d8c8a094b4a177aea6473": 2,
}


def git(*args):
    return subprocess.check_output(["git", *args])


def digest(value):
    return hashlib.sha256(value).hexdigest()


def contains_marker(value):
    value = value.lower()
    return any(digest(match[1]) == marker for pattern, marker in MARKERS for match in pattern.finditer(value))


def scan(path, contents):
    if b"\0" in contents:
        return True
    allowances = Counter(BASELINE)
    clean = True
    for number, line in enumerate(contents.splitlines(), 1):
        if contains_marker(line):
            fingerprint = digest(path + b"\0" + line)
            if allowances[fingerprint] == 0:
                print(f"{os.fsdecode(path)}:{number}: new private marker")
                clean = False
            else:
                allowances[fingerprint] -= 1
    return clean


def main():
    os.chdir(Path(__file__).resolve().parents[1])
    paths = set(git("ls-files", "-z", "--cached", "--others", "--exclude-standard").split(b"\0")) - {b""}
    divergent = set(git("diff", "--no-renames", "--name-only", "-z", "--").split(b"\0"))
    clean = True
    for name in sorted(paths):
        if contains_marker(name):
            print("New private marker in a publishable path")
            clean = False
            continue
        path = Path(os.fsdecode(name))
        if path.is_symlink():
            clean = scan(name, os.fsencode(os.readlink(path))) and clean
        elif path.is_file():
            clean = scan(name, path.read_bytes()) and clean
        if name in divergent:
            clean = scan(name, git("show", f":{os.fsdecode(name)}")) and clean
    if clean:
        print("Release privacy check passed")
    return int(not clean)


def verify_resources(resources):
    if resources.is_dir() and any(
        entry.name.lower() in ("opencode-proxy", "opencode-proxy.json") or contains_marker(os.fsencode(entry.name))
        for entry in resources.iterdir()
    ):
        print("Public releases cannot contain the local OpenCode proxy bundle", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--release-resources":
        raise SystemExit(verify_resources(Path(sys.argv[2])))
    if len(sys.argv) != 1:
        raise SystemExit("Usage: check-release-privacy.py [--release-resources directory]")
    raise SystemExit(main())
