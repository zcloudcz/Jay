#!/usr/bin/env python3
"""Vendors the frozen 1.0.0 build 10 receiver (package S03 of the spaces work).

Copies, byte for byte from the release commit, the whole `calltype_protocol`
and `calltype_core` libraries plus the transitive closure of the app files the
old inbox and backup importer need, and writes `manifest.json` with the
SHA-256 of every vendored file. Run from the repository root:

    python3 src/client/calltype/test/compat/v1_0_0_b10/vendor.py

WHY a script: the frozen copy must never be edited by hand. Re-running it on
the same commit must reproduce the tree exactly; `manifest_test.dart` checks
the hashes on every test run (also on CI, where the release commit may be
missing from a shallow clone).
"""

import hashlib
import json
import os
import posixpath
import re
import subprocess
import sys

# Android versionCode 10 = Play production 1.0.0 (10), android-play.yml run 9.
DEFAULT_COMMIT = "ae3e43a"
HERE = "src/client/calltype/test/compat/v1_0_0_b10"
FROZEN = HERE + "/frozen"

# Package name -> lib path at the release commit.
PACKAGES = {
    "calltype": "src/client/calltype/lib/",
    "calltype_core": "src/client/calltype_core/lib/",
    "calltype_protocol": "src/client/calltype_protocol/lib/",
}

# Entry points of the frozen app subset: the inbox decode and apply code, the
# backup importer, and the old test helpers later packages need to drive
# them (a whole device, the fake multi-device server).
APP_ROOTS = [
    "src/client/calltype/lib/features/chat/message_inbox_service.dart",
    "src/client/calltype/lib/features/backup/backup_import.dart",
    "src/client/calltype/test/helpers/test_device.dart",
    "src/client/calltype/test/helpers/fake_multi_device_server.dart",
]

# Copied whole (not only their closure): later packages may need any codec.
WHOLE_TREES = [
    "src/client/calltype_core/lib/",
    "src/client/calltype_protocol/lib/",
]

EXTRA_FILES = [
    "src/client/calltype_core/pubspec.yaml",
    # The release CI generated database.g.dart with the drift_dev of this
    # lock; the frozen copy is regenerated with the same versions.
    "src/client/calltype_core/pubspec.lock",
    "src/client/calltype_protocol/pubspec.yaml",
    # gen-l10n input for lib/l10n/l10n.dart (participant_colors.dart imports
    # it). English only: the generated class needs one template ARB.
    "src/client/calltype/l10n.yaml",
    "src/client/calltype/lib/l10n/app_en.arb",
]

# Generated at build time, never committed at the release commit.
GENERATED = {
    "src/client/calltype_core/lib/storage/database.g.dart",
    "src/client/calltype/lib/l10n/app_localizations.dart",
}

URI = re.compile(r"'([^']+)'")
DIRECTIVE = re.compile(r"^(?:import|export|part)\b[^;]*;", re.M | re.S)


def git(*args):
    return subprocess.check_output(["git", *args])


def show(commit, path):
    return git("show", f"{commit}:{path}")


def closure(commit, roots):
    seen, todo = set(), list(roots)
    while todo:
        path = todo.pop()
        if path in seen or path in GENERATED:
            continue
        source = show(commit, path).decode()
        seen.add(path)
        for directive in DIRECTIVE.findall(source):
            # All quoted URIs, conditional import targets included.
            for uri in URI.findall(directive):
                if uri.startswith("dart:"):
                    continue
                if uri.startswith("package:"):
                    name, rest = uri[len("package:"):].split("/", 1)
                    if name in PACKAGES:
                        todo.append(PACKAGES[name] + rest)
                    continue
                todo.append(posixpath.normpath(
                    posixpath.join(posixpath.dirname(path), uri)))
    return seen


def target(path):
    """Release path -> vendored path (src/client/<pkg>/... -> frozen/<pkg>/...)."""
    assert path.startswith("src/client/"), path
    return FROZEN + "/" + path[len("src/client/"):]


def main():
    commit = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_COMMIT
    commit = git("rev-parse", commit).decode().strip()
    files = set(EXTRA_FILES)
    for tree in WHOLE_TREES:
        files.update(
            p for p in git("ls-tree", "-r", "--name-only", commit, tree)
            .decode().split()
        )
    files.update(closure(commit, APP_ROOTS))
    manifest = {}
    for path in sorted(files):
        data = show(commit, path)
        out = target(path)
        os.makedirs(os.path.dirname(out), exist_ok=True)
        with open(out, "wb") as f:
            f.write(data)
        manifest[out[len(HERE) + 1:]] = {
            "source": path,
            "sha256": hashlib.sha256(data).hexdigest(),
        }
    with open(HERE + "/manifest.json", "w") as f:
        json.dump(
            {"releaseCommit": commit, "files": manifest}, f, indent=2,
            sort_keys=True)
        f.write("\n")
    print(f"{len(manifest)} files from {commit}")


if __name__ == "__main__":
    main()
