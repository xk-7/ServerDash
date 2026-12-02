#!/usr/bin/env python3
"""Synthetic Git fixtures only; no app, server or external dependencies."""

import hashlib
import importlib.util
import json
import pathlib
import subprocess
import sys
import tempfile
import unittest


SCRIPT = pathlib.Path(__file__).with_name("build-input-manifest.py")
SPEC = importlib.util.spec_from_file_location("build_input_manifest", SCRIPT)
MANIFEST = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MANIFEST)


class BuildInputManifestTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="serverdash manifest ")
        self.addCleanup(self.temporary.cleanup)
        self.root = pathlib.Path(self.temporary.name) / "repo with spaces"
        self.root.mkdir()
        self.git("init", "--quiet")

    def git(self, *arguments):
        return subprocess.check_output(["git", "-C", str(self.root), *arguments])

    def write(self, name, content="fixture", tracked=False):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        if tracked:
            self.git("add", "-f", "--", name)
        return path

    def test_build_roots_include_tracked_and_relevant_untracked_inputs(self):
        included = [
            "Sources/App.swift", "Tests/Fixture.json", "Scripts/build.sh",
            "Native/Bridge.m", "Native/Bridge.h", "Resources/icon data.png",
            "Vendor/SwiftTerm/Sources/SwiftTerm/Terminal.swift",
            "Vendor/Citadel/Sources/CCitadelBcrypt/include/bcrypt.h",
            "Vendor/ZIPFoundation/Resources/data.bin",
            "Vendor/SwiftTerm/Package.swift", "Vendor/SwiftTerm/Package@swift-6.0.swift",
            "Vendor/SwiftTerm/Package.resolved", "Vendor/RDP/dependencies.sha256",
            "Vendor/RDP/FreeRDP-WinPR-LICENSE", "project.yml", "Package.resolved",
            "ServerDash.xcodeproj/project.pbxproj",
            "ServerDash.xcodeproj/project.xcworkspace/contents.xcworkspacedata",
            "ServerDash.xcodeproj/xcshareddata/xcschemes/ServerDash.xcscheme",
            "ServerDash.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
            "Sources/spaces and\n换行.swift",
        ]
        for index, name in enumerate(included):
            self.write(name, tracked=index % 2 == 0)
        manifest = MANIFEST.build_manifest(self.root)
        expected = hashlib.sha256(b"fixture").hexdigest()
        self.assertEqual(manifest, {name: expected for name in included})
        # Every category affects identity through its actual working-tree bytes.
        for name in included:
            with self.subTest(name=name):
                self.write(name, "changed")
                self.assertNotEqual(MANIFEST.build_manifest(self.root), manifest)
                self.write(name)

    def test_outputs_credentials_user_data_and_unrelated_paths_are_excluded(self):
        excluded = [
            ".build/out.swift", "dist/app.zip", "DerivedData/cache", "Docs/report.json",
            "Website/index.html", "Mobile/Sources/App.swift",
            "Vendor/SwiftTerm/.build/checkouts/dep/Sources/file.swift",
            "Vendor/SwiftTerm/Tests/Test.swift", "Vendor/SwiftTerm/README.md",
            "Resources/dist/output.png", "Sources/DerivedData/output.swift",
            "Sources/.derivedData-local/cache", "Scripts/__pycache__/cached.pyc",
            "Sources/.env.local", "Resources/private.key", "Resources/certificate.p12",
            "Resources/credentials/data.json", "Resources/user-data/servers.json",
            "ServerDash.xcodeproj/xcuserdata/user.xcuserdatad/WorkspaceSettings.xcsettings",
        ]
        for name in excluded:
            self.write(name, tracked=True)
        self.write(".gitignore", "Sources/ignored.swift\n")
        self.write("Sources/ignored.swift")
        self.write("Sources/.git/local-metadata")
        self.assertEqual(MANIFEST.build_manifest(self.root), {})
        # Tracked files remain inputs even when an ignore rule matches them.
        self.git("add", "-f", "Sources/ignored.swift")
        self.assertEqual(list(MANIFEST.build_manifest(self.root)), ["Sources/ignored.swift"])

    def test_deleted_inputs_are_absent_before_and_after_staging_deletion(self):
        path = self.write("Native/deleted.m", tracked=True)
        original = MANIFEST.build_manifest(self.root)
        path.unlink()
        self.assertEqual(MANIFEST.build_manifest(self.root), {})
        self.git("rm", "--cached", "-f", "--", "Native/deleted.m")
        self.assertEqual(MANIFEST.build_manifest(self.root), {})
        self.write("Native/deleted.m")
        self.assertEqual(MANIFEST.build_manifest(self.root), original)

    def test_cli_is_deterministic_and_keeps_the_digest_dictionary_format(self):
        self.write("Sources/z.swift", tracked=True)
        self.write("Sources/a.swift")
        target = self.root / ".build" / "manifest with spaces.json"
        target.parent.mkdir()
        command = [sys.executable, str(SCRIPT), str(self.root), str(target)]
        subprocess.check_call(command)
        first = target.read_bytes()
        self.git("add", "Sources/a.swift")
        subprocess.check_call(command)
        self.assertEqual(target.read_bytes(), first)
        manifest = json.loads(first)
        self.assertEqual(list(manifest), sorted(manifest))
        self.assertTrue(all(len(value) == 64 for value in manifest.values()))

    def test_symlink_inputs_fail_without_reading_targets_or_writing_a_manifest(self):
        outside = pathlib.Path(self.temporary.name) / "outside.swift"
        outside.write_text("must not be read")
        self.write("Sources/regular.swift")
        link = self.root / "Sources/link.swift"
        for target in (outside, self.root / "Sources/regular.swift", outside / "missing"):
            with self.subTest(target=target):
                link.symlink_to(target)
                with self.assertRaisesRegex(ValueError, "symlink build input"):
                    MANIFEST.build_manifest(self.root)
                link.unlink()
        # An ancestor link can hide behind Git's cached, formerly regular file.
        tracked = self.write("Native/sub/bridge.m", tracked=True)
        tracked.unlink()
        tracked.parent.rmdir()
        tracked.parent.symlink_to(outside.parent, target_is_directory=True)
        output = self.root / "manifest.json"
        result = subprocess.run(
            [sys.executable, str(SCRIPT), str(self.root), str(output)],
            capture_output=True, text=True,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("symlink build input", result.stderr)
        self.assertFalse(output.exists())


if __name__ == "__main__":
    unittest.main()
