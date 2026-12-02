#!/usr/bin/env python3
"""Write the macOS benchmark's repository input snapshot (path -> SHA-256).

Include tracked and non-ignored untracked inputs, hashing working-tree bytes.
Missing/deleted files are absent, so deletion changes the manifest without
changing its existing dictionary-of-digests format. Staging does not change
identity. Output is sorted and independent of Git's listing order.

This is a repository snapshot, not a hash of SDKs or dependency build caches:
toolchain metadata is recorded separately by benchmark-macos.sh. Vendor package
sources, manifests/locks and the RDP dependency pins identify dependency inputs.
Keep the roots below in sync with project.yml and the checked-in Xcode project.
Symlink inputs (including ancestor directories) fail closed before reading their
targets; silently omitting them would give an incomplete build identity.
"""

import hashlib
import json
import os
import pathlib
import stat
import subprocess
import sys


INPUT_ROOTS = (
    "Sources", "Tests", "Scripts", "Native", "Resources", "Vendor",
    "ServerDash.xcodeproj", "project.yml", "Package.swift", "Package.resolved",
)
EXCLUDED_PARTS = {
    ".git", ".build", "dist", "deriveddata", ".deriveddata", "xcuserdata",
    "__pycache__", ".ssh", ".aws", "credentials", "secrets", "user-data",
}
SECRET_SUFFIXES = {".pem", ".key", ".p12", ".pfx", ".mobileprovision", ".keychain"}


def is_build_input(name):
    path = pathlib.PurePosixPath(name)
    parts = path.parts
    if any(part.lower() in EXCLUDED_PARTS or part.lower().startswith(".deriveddata-")
           for part in parts):
        return False
    if (path.name.startswith(".env") or path.name in {".netrc", "id_rsa", "id_ed25519"}
            or path.suffix.lower() in SECRET_SUFFIXES):
        return False
    if parts[0] == "Vendor":
        # Package examples, upstream tests and documentation are not app inputs.
        return len(parts) >= 3 and (
            parts[1] == "RDP"
            or parts[2] in {"Sources", "Resources", "Package.swift", "Package.resolved"}
            or (parts[2].startswith("Package@swift-") and parts[2].endswith(".swift"))
        )
    if parts[0] == "ServerDash.xcodeproj":
        return (path.name in {"project.pbxproj", "contents.xcworkspacedata", "Package.resolved"}
                or ("xcshareddata" in parts and path.suffix in {
                    ".xcscheme", ".xcsettings", ".xcconfig", ".xctestplan"
                }))
    return parts[0] in INPUT_ROOTS


def input_digest(root, name):
    path = root
    # lstat each component: even a tracked file's parent may have been replaced
    # by a symlink to an external directory. Do not follow or read that target.
    for component in pathlib.PurePosixPath(name).parts:
        path /= component
        try:
            mode = path.lstat().st_mode
        except FileNotFoundError:
            return None
        if stat.S_ISLNK(mode):
            raise ValueError("symlink build input is unsupported: " + name)
    if not stat.S_ISREG(mode):
        raise ValueError("build input is not a regular file: " + name)
    return hashlib.sha256(path.read_bytes()).hexdigest()


def build_manifest(root):
    paths = subprocess.check_output([
        "git", "-C", str(root), "ls-files", "-z", "--cached", "--others",
        "--exclude-standard", "--", *INPUT_ROOTS,
    ])
    manifest = {}
    for name in sorted({os.fsdecode(path) for path in paths.split(b"\0") if path}):
        if is_build_input(name):
            digest = input_digest(root, name)
            if digest is not None:
                manifest[name] = digest
    return manifest


def main():
    root, target = map(pathlib.Path, sys.argv[1:])
    manifest = build_manifest(root)
    target.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
