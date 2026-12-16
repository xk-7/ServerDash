#!/usr/bin/env python3
"""Exercise release staging offline with synthetic apps and a private tool path."""

import os
from pathlib import Path
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile


SCRIPTS = Path(__file__).resolve().parent
RELEASE = "build-release-artifacts.sh"
NORMALIZE = "normalize-release-permissions.sh"
MARK_UTF8 = "mark-zip-utf8.py"
IPHONE_ID = "10000000-0000-4000-8000-000000000001"
IPAD_ID = "20000000-0000-4000-8000-000000000002"
RESOURCE = "nested dir/资源.dat"
RESOURCE_FORK = b"fixture resource fork"


def write(path, content, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)
    path.chmod(mode)


def snapshot(root):
    result = {}
    for path in [root, *root.rglob("*")]:
        mode = path.lstat().st_mode
        if stat.S_ISLNK(mode):
            entry = (None, os.readlink(path))
        else:
            entry = (stat.S_IMODE(mode), path.read_bytes() if stat.S_ISREG(mode) else None)
        result[path.relative_to(root)] = entry
    return result


class ReleasePermissionsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="serverdash release ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        scripts = self.root / "Scripts"
        # PlistBuddy is the only development tool called by absolute path.
        write(scripts / RELEASE, (SCRIPTS / RELEASE).read_text().replace("/usr/libexec/PlistBuddy", "PlistBuddy"))
        if (SCRIPTS / NORMALIZE).exists():
            shutil.copyfile(SCRIPTS / NORMALIZE, scripts / NORMALIZE)
        shutil.copyfile(SCRIPTS / MARK_UTF8, scripts / MARK_UTF8)
        write(scripts / "resolve-release-destinations.py",
              f"import sys\nif sys.argv[1] != '--check-devices': print('{IPHONE_ID} {IPAD_ID}')\n")
        for name in ("dev-doctor.sh", "ensure-rdp-dependencies.sh"):
            write(scripts / name, "exit 0")
        write(scripts / "verify-ci-release.sh", 'echo "release $1" >> "$HOME/signing"')
        write(self.root / "project.yml", "CURRENT_PROJECT_VERSION: 42\n")
        write(self.root / "Docs/RELEASE_NOTES_1.2.3.md", "notice")
        write(self.root / "Docs/SIMULATOR_INSTALL.md", "install", 0o700)
        write(self.root / "outside/data", "untouched")
        (self.root / "outside").chmod(0o700)
        (self.root / "packed").mkdir()

        tools = self.root / "bin"
        tools.mkdir()
        for name in "awk bash basename cp dirname find ls mkdir paste rm sort tr".split():
            (tools / name).symlink_to(shutil.which(name, path="/bin:/usr/bin"))
        (tools / "python3").symlink_to(sys.executable)

        def stub(name, body):
            write(tools / name, "#!/bin/bash\nset -eu\n" + body, 0o700)

        for name in ("xcodegen", "xcrun", "shasum", "otool"):
            stub(name, "exit 0")
        stub("xcodebuild", """
            while [[ $# -gt 0 ]]; do
                if [[ $1 == -destination && $2 == "platform=iOS Simulator,"* ]]; then
                    echo "$2" >> "$HOME/destinations"
                fi
                shift
            done
        """)
        stub("PlistBuddy", '[[ $2 == *CFBundleVersion ]] && echo 42 || echo 1.2.3')
        stub("lipo", 'echo "arm64 x86_64"')
        # Even a broken implementation must never follow a link to the real /Applications.
        stub("ln", '[[ $1 == -s && $2 == /Applications ]]\n/bin/ln -s "$HOME/outside" "$3"')
        stub("codesign", """
            app="${!#}"
            if [[ $1 == --verify ]]; then
                echo "verify $app" >> "$HOME/signing"
            else
                echo "sign $app" >> "$HOME/signing"
                umask 077
                mkdir -p "$app/Contents/_CodeSignature"
                printf signed > "$app/Contents/_CodeSignature/CodeResources"
            fi
        """)
        # Snapshot at the actual packaging boundary, preserving modes and links.
        stub("hdiutil", """
            if [[ $1 == create ]]; then
                while [[ $1 != -srcfolder ]]; do shift; done
                cp -RPp "$2" "$HOME/packed/"
            fi
        """)
        stub("ditto", """
            cp -RPp "${@: -2:1}" "$HOME/packed/"
            /usr/bin/ditto "$@"
            cp -p "${!#}" "$HOME/packed/"
        """)
        stub("chmod", """
            if [[ $FAIL_CHMOD == 1 ]]; then echo injected >&2; exit 17; fi
            exec /bin/chmod "$@"
        """)

        self.build = self.root / ".build/release-1.2.3"
        self.apps = {}
        for platform in ("macOS", "iPhone", "iPad"):
            mac = platform == "macOS"
            product = "macOS/Build/Products/Release" if mac else f"mobile-{platform}/Build/Products/Release-iphonesimulator"
            stage = "macOS-staging" if mac else f"ServerDash-{platform}-Simulator"
            app = self.build / product / ("ServerDash.app" if mac else "ServerDashMobile.app")
            main = Path("Contents/MacOS/ServerDash" if mac else "ServerDashMobile")
            resources = app / "Contents" if mac else app
            write(app / main, platform)
            write(resources / "Info.plist", "metadata")
            write(resources / "nested dir/.data\nfile", "data")
            write(resources / "nested dir/helper", "helper", 0o700)
            write(resources / "nested dir/library", "library", 0o610)
            if not mac:
                write(resources / RESOURCE, "signed contents")
                (resources / RESOURCE / "..namedfork/rsrc").write_bytes(RESOURCE_FORK)
                write(resources / "_CodeSignature/CodeResources", "synthetic signature")
                (resources / "nested dir/alias").symlink_to("helper")
            (resources / "nested dir").chmod(0o700)
            (resources / "external").symlink_to(self.root / "outside")
            (resources / "file link").symlink_to(self.root / "outside/data")
            (resources / "broken").symlink_to("missing")
            self.apps[stage] = (app, main)

    def release(self, mask, fail=False):
        sources = [self.root / "outside", self.root / "Docs", *(app for app, _ in self.apps.values())]
        self.before = {path: snapshot(path) for path in sources}
        self.addCleanup(lambda: self.assertEqual({path: snapshot(path) for path in sources}, self.before))
        return subprocess.run(
            ["/bin/bash", "Scripts/" + RELEASE, "1.2.3"], cwd=self.root, umask=mask,
            env=dict(PATH=str(self.root / "bin"), HOME=str(self.root), TMPDIR=str(self.root),
                     REUSE_BUILD="1", FAIL_CHMOD=str(int(fail))),
            capture_output=True, text=True,
        )

    def check_release(self, mask):
        result = self.release(mask)
        self.assertEqual(result.returncode, 0, result.stderr)
        for stage, (app, main) in self.apps.items():
            with self.subTest(stage=stage):
                expected = {Path("."): (0o755, None)}
                for path, (mode, data) in self.before[app].items():
                    if mode is not None:
                        mode = 0o755 if data is None or path == main or mode & 0o111 else 0o644
                    expected[app.name / path] = (mode, data)
                if stage == "macOS-staging":
                    signature = Path(app.name) / "Contents/_CodeSignature"
                    expected[signature] = (0o755, None)
                    expected[signature / "CodeResources"] = (0o644, b"signed")
                    expected[Path("Applications")] = (None, str(self.root / "outside"))
                else:
                    expected[Path("安装说明.md")] = (0o644, b"install")
                actual = snapshot(self.root / "packed" / stage)
                errors = [f"{path}: {actual[path][0]:04o}, expected {mode:04o}"
                          for path, (mode, _) in expected.items()
                          if mode and path in actual and actual[path][0] and actual[path][0] != mode]
                if errors:
                    self.fail("\n".join(errors))
                self.assertEqual(actual, expected)
                if stage != "macOS-staging":
                    self.check_zip(stage, expected, mask)
        mac_app = self.build / "macOS-staging/ServerDash.app"
        self.assertEqual((self.root / "signing").read_text().splitlines(),
                         [f"{step} {mac_app}" for step in ("sign", "verify", "release")])
        self.assertEqual((self.root / "destinations").read_text().splitlines(),
                         [f"platform=iOS Simulator,id={udid}" for udid in (IPHONE_ID, IPAD_ID)])

    def check_zip(self, stage, expected, mask):
        name = stage.replace("ServerDash-", "ServerDash-1.2.3-") + ".zip"
        path = self.root / "dist/v1.2.3" / name
        original = bytearray((self.root / "packed" / name).read_bytes())
        with zipfile.ZipFile(path) as archive:
            self.assertIsNone(archive.testzip())
            self.assertEqual(archive.read(f"{stage}/安装说明.md"), b"install")
            self.assertEqual(archive.read(f"{stage}/ServerDashMobile.app/{RESOURCE}"), b"signed contents")
            # No change to data, AppleDouble, executable modes or metadata except bit 11.
            central = archive.start_dir
            entries = {}
            for info in archive.infolist():
                if not info.filename.isascii():
                    self.assertTrue(info.flag_bits & 0x800, info.filename)
                    original[central + 9] |= 0x08
                    original[info.header_offset + 7] |= 0x08
                central += 46 + sum(struct.unpack_from("<HHH", original, central + 28))
                if info.filename.startswith("__MACOSX/"):
                    continue
                relative = Path(info.filename).relative_to(stage)
                self.assertNotIn(relative, entries)
                mode = info.external_attr >> 16
                if stat.S_ISLNK(mode):
                    entries[relative] = (None, archive.read(info).decode())
                else:
                    entries[relative] = (stat.S_IMODE(mode), None if info.is_dir() else archive.read(info))
            self.assertEqual(entries, expected)
        self.assertEqual(path.read_bytes(), original)

        extracted = self.root / "extracted"
        subprocess.run(["/usr/bin/ditto", "-x", "-k", path, extracted], check=True, umask=mask)
        self.assertEqual(snapshot(extracted / stage), expected)
        fork = extracted / stage / "ServerDashMobile.app" / RESOURCE / "..namedfork/rsrc"
        self.assertEqual(fork.read_bytes(), RESOURCE_FORK)

    def test_restrictive_umask(self):
        self.check_release(0o077)

    def test_standard_umask(self):
        self.check_release(0o022)

    def test_chmod_failure_stops_packaging(self):
        result = self.release(0o077, fail=True)
        self.assertIn("injected", result.stderr)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list((self.root / "packed").iterdir()), [])

    def test_linked_build_is_rejected_before_cleanup(self):
        target = self.build.rename(self.root / "linked build")
        self.build.symlink_to(target)
        marker = target / "macOS-staging/marker"
        write(marker, "untouched")
        result = self.release(0o077)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(marker.read_text(), "untouched")
        self.assertEqual(list((self.root / "packed").iterdir()), [])

    def test_linked_signature_is_rejected(self):
        app, _ = self.apps["macOS-staging"]
        (app / "Contents/_CodeSignature").symlink_to(self.root / "outside")
        result = self.release(0o077)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "signing").exists())

    def test_linked_nested_signature_resources_are_rejected_before_signing(self):
        app, _ = self.apps["macOS-staging"]
        signature = app / "Contents/Frameworks/Test.framework/_CodeSignature"
        signature.mkdir(parents=True)
        (signature / "CodeResources").symlink_to(self.root / "outside/data")
        result = self.release(0o077)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Refusing to sign through symbolic links", result.stderr)
        self.assertFalse((self.root / "signing").exists())

    def test_linked_main_is_rejected(self):
        stage = "ServerDash-iPhone-Simulator"
        app, main = self.apps[stage]
        (app / main).unlink()
        (app / main).symlink_to(self.root / "outside/data")
        result = self.release(0o077)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "packed" / stage).exists())


class ZipHeaderTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="serverdash zip ")
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name) / "fixture.zip"
        # Start from a correctly marked reference, then simulate ditto versions
        # that omit the UTF-8 flags. Include ZIP64 and misleading signatures.
        with zipfile.ZipFile(self.path, "w") as archive:
            for name in ("安装说明.md", "资源.dat"):
                info = zipfile.ZipInfo(name)
                info.comment = b"PK\x01\x02"
                with archive.open(info, "w", force_zip64=True) as stream:
                    stream.write(b"PK\x03\x04binary PK\x01\x02" * 10)
        self.reference = self.path.read_bytes()
        original = bytearray(self.reference)
        with zipfile.ZipFile(self.path) as archive:
            self.data_end = archive.start_dir
            central = self.data_end
            for entry in archive.infolist():
                self.local = entry.header_offset
                self.central = central
                original[self.local + 7] &= ~0x08
                original[central + 9] &= ~0x08
                central += 46 + len(entry.filename.encode()) + len(entry.extra) + len(entry.comment)
        self.path.write_bytes(original)

    def run_marker(self, path, succeeds):
        original = self.path.read_bytes()
        result = subprocess.run([sys.executable, "-IB", SCRIPTS / MARK_UTF8, path],
                                capture_output=True, text=True)
        if succeeds:
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(self.path.read_bytes(), self.reference)
        else:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Cannot mark release ZIP", result.stderr)
            self.assertEqual(self.path.read_bytes(), original)

    def test_marks_only_the_utf8_flags_and_is_idempotent(self):
        self.run_marker(self.path, succeeds=True)
        self.run_marker(self.path, succeeds=True)

    def test_malformed_names_or_contents_leave_all_headers_untouched(self):
        original = self.path.read_bytes()
        for issue, offsets in (
            ("invalid UTF-8", [self.local + 30, self.central + 46]),
            ("mismatched filename", [self.local + 30]),
            ("mismatched flags", [self.local + 7]),
            ("bad CRC", [self.data_end - 1]),
        ):
            with self.subTest(issue=issue):
                damaged = bytearray(original)
                for offset in offsets:
                    damaged[offset] = 0xFF
                self.path.write_bytes(damaged)
                self.run_marker(self.path, succeeds=False)

    def test_linked_zip_is_never_modified(self):
        alias = self.path.with_name("alias.zip")
        alias.symlink_to(self.path)
        self.run_marker(alias, succeeds=False)
        alias.unlink()
        os.link(self.path, alias)
        self.run_marker(alias, succeeds=False)


if __name__ == "__main__":
    unittest.main()
