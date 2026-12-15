#!/usr/bin/env python3
"""Exercise release staging offline with synthetic apps and a private tool path."""

import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parent
RELEASE = "build-release-artifacts.sh"
NORMALIZE = "normalize-release-permissions.sh"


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

        def stub(name, body):
            write(tools / name, "#!/bin/bash\nset -eu\n" + body, 0o700)

        for name in ("xcodegen", "xcodebuild", "shasum", "otool"):
            stub(name, "exit 0")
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
        stub("ditto", 'cp -RPp "${@: -2:1}" "$HOME/packed/"')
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
        mac_app = self.build / "macOS-staging/ServerDash.app"
        self.assertEqual((self.root / "signing").read_text().splitlines(),
                         [f"{step} {mac_app}" for step in ("sign", "verify", "release")])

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

    def test_linked_main_is_rejected(self):
        stage = "ServerDash-iPhone-Simulator"
        app, main = self.apps[stage]
        (app / main).unlink()
        (app / main).symlink_to(self.root / "outside/data")
        result = self.release(0o077)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "packed" / stage).exists())


if __name__ == "__main__":
    unittest.main()
