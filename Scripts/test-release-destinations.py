#!/usr/bin/env python3
"""Exercise both simulator gates using only isolated tools and synthetic device lists."""

import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parent
RESOLVER = "resolve-release-destinations.py"
RELEASE = "build-release-artifacts.sh"
PHONE = "iPhone 17 Pro"
PAD = "iPad Air 11-inch (M3)"
PHONE_ID = "4289D990-B180-453F-A387-7E7D68EFAB51"
PAD_ID = "EF64605C-0116-4CC7-B363-6693FA99919B"
EXTRA_ID = "029A8001-3BF0-47DC-8D38-C34C8BCAF872"
IOS = "com.apple.CoreSimulator.SimRuntime.iOS-"
HEADER = 'Available destinations for the "ServerDashMobile" scheme:\n'


def destination(udid, version="26.2", name="Renamed", platform="iOS Simulator"):
    return f"\t{{ platform:{platform}, arch:arm64, id:{udid}, OS:{version}, name:{name} }}\n"


class ReleaseDestinationTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="release destination fixture ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        scripts = self.root / "Scripts"
        scripts.mkdir()
        for script in (RESOLVER, RELEASE):
            shutil.copyfile(SCRIPTS / script, scripts / script)
        (self.root / "project.yml").write_text('CURRENT_PROJECT_VERSION: 42\nIPHONEOS_DEPLOYMENT_TARGET: "18.0"\n')
        (self.root / "Docs").mkdir()
        (self.root / "Docs/RELEASE_NOTES_1.2.3.md").write_text("1.2.3")
        (scripts / "dev-doctor.sh").write_text("exit 0\n")
        (scripts / "ensure-rdp-dependencies.sh").write_text('echo RDP >> "$HOME/calls"\nexit 37\n')
        self.tools = self.root / "bin"
        self.tools.mkdir()
        (self.tools / "python3").symlink_to(sys.executable)
        for tool in "awk bash cat dirname mkdir rm".split():
            (self.tools / tool).symlink_to(shutil.which(tool, path="/bin:/usr/bin"))

        def stub(tool, script):
            path = self.tools / tool
            path.write_text('#!/bin/bash\nset -eu\necho "$0 $*" >> "$HOME/calls"\n' + script)
            path.chmod(0o700)

        for tool in "xcodegen codesign hdiutil ditto shasum lipo otool".split():
            stub(tool, "exit 30")
        stub("xcrun", """
            [[ "$*" == "simctl list --json" ]] || exit 31
            cat "$HOME/inventory"
            exit "$SIMCTL_STATUS"
        """)
        stub("xcodebuild", """
            [[ " $* " == *" -resolvePackageDependencies "* ]] && exit 0
            [[ " $* " == *" -showdestinations "* && " $* " == *" -scheme ServerDashMobile "* &&
               " $* " == *" -configuration Release "* && " $* " == *" -disableAutomaticPackageResolution "* &&
               " $* " == *" -onlyUsePackageVersionsFromResolvedFile "* &&
               " $* " == *" -clonedSourcePackagesDirPath $HOME/.build/release-1.2.3/SourcePackages "* ]] || exit 32
            if [[ -n "$DESTINATIONS_ON_STDERR" ]]; then
                cat "$HOME/destinations" >&2
            else
                cat "$HOME/destinations"
            fi
            exit "$XCODE_STATUS"
        """)
        self.inventory = {"devicetypes": [], "devices": {}, "runtimes": []}
        self.phone = self.add_device(PHONE, PHONE_ID)
        self.pad = self.add_device(PAD, PAD_ID)
        self.available = HEADER + destination(PHONE_ID) + destination(PAD_ID)
        self.calls = self.root / "calls"
        self.cache = self.root / ".build/release-1.2.3/SourcePackages"

    def add_device(self, model, udid, version="26.2"):
        type_id = "com.apple.CoreSimulator.SimDeviceType." + model.replace(" ", "-").replace("(", "").replace(")", "")
        kind = {"name": model, "identifier": type_id}
        if kind not in self.inventory["devicetypes"]:
            self.inventory["devicetypes"].append(kind)
        runtime = IOS + version.replace(".", "-")
        if runtime not in self.inventory["devices"]:
            self.inventory["devices"][runtime] = []
            self.inventory["runtimes"].append({"identifier": runtime, "version": version, "isAvailable": True})
        device = {"deviceTypeIdentifier": type_id, "name": "Renamed", "udid": udid, "isAvailable": True}
        self.inventory["devices"][runtime].append(device)
        return device

    def execute(self, *, release=False, precheck=False, inventory=None, **overrides):
        self.calls.write_text("")
        (self.root / "inventory").write_text(json.dumps(self.inventory) if inventory is None else inventory)
        (self.root / "destinations").write_text(self.available)
        args = [sys.executable, "-IB", "Scripts/" + RESOLVER, "--check-devices" if precheck else str(self.cache)]
        if release:
            args = ["/bin/bash", "Scripts/" + RELEASE, "1.2.3"]
        env = dict(PATH=str(self.tools), HOME=str(self.root), TMPDIR=str(self.root),
                   SIMCTL_STATUS="0", XCODE_STATUS="0", DESTINATIONS_ON_STDERR="")
        return subprocess.run(args, cwd=self.root, env={**env, **overrides}, text=True, capture_output=True, timeout=10)

    def assert_pair(self, phone=PHONE_ID, pad=PAD_ID):
        result = self.execute()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f"{phone} {pad}\n")

    def assert_rejected(self, reason, **kwargs):
        result = self.execute(**kwargs)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(reason, result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        if not kwargs.get("release"):
            self.assertEqual(result.stdout, "")

    def test_renamed_devices_and_duplicate_architecture_rows(self):
        self.phone["name"] = "Lab device, punctuation: OK"
        phone = destination(PHONE_ID.lower(), "26.2.0", self.phone["name"])
        self.available = HEADER + phone + phone.replace("arm64", "x86_64") + destination(PAD_ID)
        self.assert_pair()

    def test_diagnostic_stream_destinations_do_not_leak_user_device_names(self):
        self.available = HEADER + destination(PAD_ID, name="Private fixture name") + destination(PHONE_ID)
        result = self.execute(DESTINATIONS_ON_STDERR="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f"{PHONE_ID} {PAD_ID}\n")
        self.assertNotIn("Private fixture name", result.stderr)

    def test_each_model_uses_newest_eligible_numeric_runtime_independently(self):
        self.add_device(PHONE, EXTRA_ID, "26.10")
        self.available += destination(EXTRA_ID, "26.10")
        self.assert_pair(EXTRA_ID)
        self.available = HEADER + destination(PHONE_ID) + destination(PAD_ID)
        self.assert_pair()

    def test_stable_tie_break_and_unavailable_devices(self):
        candidate = self.add_device(PHONE, EXTRA_ID)
        self.available += destination(EXTRA_ID)
        self.assert_pair(EXTRA_ID)
        self.inventory["devices"][IOS + "26-2"].reverse()
        self.assert_pair(EXTRA_ID)
        candidate["isAvailable"] = False
        self.assert_pair()

    def test_wrong_model_with_the_expected_display_name_never_substitutes(self):
        self.inventory["devices"][IOS + "26-2"].remove(self.pad)
        self.assert_rejected(PAD, precheck=True)
        self.add_device("iPad Air 11-inch (M4)", EXTRA_ID)["name"] = PAD
        self.available += destination(EXTRA_ID, name=PAD)
        self.assert_rejected(PAD)

    def test_runtime_must_support_the_requested_device_type(self):
        runtime = self.inventory["runtimes"][0]
        runtime["supportedDeviceTypes"] = [{"identifier": self.pad["deviceTypeIdentifier"]}]
        self.assert_rejected(PHONE, precheck=True)
        runtime["supportedDeviceTypes"].append({"identifier": self.phone["deviceTypeIdentifier"]})
        self.assert_pair()
        self.phone["availabilityError"] = "unavailable"
        self.assert_rejected(PHONE, precheck=True)

    def test_deployment_floor_tracks_project_and_rejects_ambiguous_settings(self):
        spec = self.root / "project.yml"
        spec.write_text("        IPHONEOS_DEPLOYMENT_TARGET: '26.3'\n")
        self.assert_rejected(PHONE, precheck=True)
        spec.write_text(spec.read_text() + "        IPHONEOS_DEPLOYMENT_TARGET: 26.2\n")
        self.assert_rejected("IPHONEOS_DEPLOYMENT_TARGET", precheck=True)
        spec.write_text("        IPHONEOS_DEPLOYMENT_TARGET: 26.2\n")
        self.assert_pair()

    def test_invalid_unavailable_and_below_deployment_target_runtimes(self):
        runtime = self.inventory["runtimes"][0]
        runtime["isAvailable"] = False
        self.assert_rejected(PHONE, precheck=True)
        self.add_device(PHONE, EXTRA_ID, "17.9")
        self.assert_rejected(PHONE, precheck=True)
        runtime["isAvailable"] = True
        runtime["version"] = "not a runtime"
        self.assert_rejected(PHONE, precheck=True)

    def test_missing_and_poisoned_udids_cannot_become_build_arguments(self):
        for invalid in (None, "", "not-a-uuid", "00000000-0000-0000-0000-000000000000", PHONE_ID + ",OS=latest", PAD_ID):
            with self.subTest(udid=invalid):
                self.phone["udid"] = invalid
                self.assert_rejected(PHONE, precheck=True)

    def test_only_matching_available_xcode_scheme_simulator_and_os_are_valid(self):
        for bad in (destination(PAD_ID, "26.1"), destination(PAD_ID, platform="iOS"),
                    destination(EXTRA_ID, name=PAD), destination(PAD_ID, name="Unavailable, error:unavailable"),
                    HEADER.replace("Available", "Ineligible") + destination(PAD_ID),
                    HEADER.replace("ServerDashMobile", "ServerDash") + destination(PAD_ID)):
            with self.subTest(row=bad):
                self.available = HEADER + destination(PHONE_ID) + bad
                self.assert_rejected(PAD)

    def test_invalid_inventory_and_command_failures_return_no_partial_output(self):
        for raw in ("", "{", "[]", '{"devices":null}'):
            with self.subTest(raw=raw):
                self.assert_rejected("simctl", inventory=raw)
        self.assert_rejected("simctl", SIMCTL_STATUS="9")
        self.assert_rejected("xcodebuild", XCODE_STATUS="65")

    def test_missing_device_stops_release_before_cleanup_or_dependencies(self):
        marker = self.root / "dist/v1.2.3/marker"
        marker.parent.mkdir(parents=True)
        marker.write_text("keep")
        self.phone["isAvailable"] = False
        self.assert_rejected(PHONE, release=True)
        self.assertEqual(marker.read_text(), "keep")
        self.assertEqual(self.calls.read_text().splitlines(), [f"{self.tools}/xcrun simctl list --json"])

    def test_default_release_uses_current_app_version_and_notice(self):
        # A stale default can otherwise keep selecting the previous release's directory.
        project = (SCRIPTS.parent / "project.yml").read_text()
        versions = re.findall(r'^\s*MARKETING_VERSION: "(\d+\.\d+\.\d+)"$', project, re.M)
        self.assertEqual(len(versions), 3)
        self.assertEqual(len(set(versions)), 1)
        notice = SCRIPTS.parent / f"Docs/RELEASE_NOTES_{versions[0]}.md"
        self.assertIn(versions[0], notice.read_text())
        shutil.copyfile(notice, self.root / "Docs" / notice.name)
        (self.root / "Scripts/dev-doctor.sh").write_text('echo "$*" > "$HOME/calls"\nexit 36\n')
        result = subprocess.run(["/bin/bash", "Scripts/" + RELEASE], cwd=self.root,
                                env=dict(PATH=str(self.tools), HOME=str(self.root), TMPDIR=str(self.root)),
                                capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 36, result.stderr)
        self.assertEqual(self.calls.read_text(), f"--release {versions[0]}\n")

    def test_ineligible_destination_stops_release_before_rdp_or_compilation(self):
        self.available = HEADER + destination(PAD_ID)
        self.assert_rejected(PHONE, release=True)
        calls = self.calls.read_text()
        self.assertLess(calls.index("-resolvePackageDependencies"), calls.index("-showdestinations"))
        self.assertNotIn("RDP", calls)
        self.assertNotIn(" build\n", calls)

    def test_scheme_preflight_failure_keeps_previous_release_outputs(self):
        marker = self.root / "dist/v1.2.3/marker"
        marker.parent.mkdir(parents=True)
        self.available = HEADER + destination(PHONE_ID)
        for reuse in ("0", "1"):
            with self.subTest(reuse=reuse):
                marker.write_text("keep")
                self.assert_rejected(PAD, release=True, REUSE_BUILD=reuse)
                self.assertTrue(marker.is_file())
                self.assertEqual(marker.read_text(), "keep")

    def test_both_preflights_must_succeed_before_rdp_even_with_reuse(self):
        result = self.execute(release=True, REUSE_BUILD="1")
        self.assertEqual(result.returncode, 37, result.stderr)
        calls = self.calls.read_text()
        self.assertEqual(calls.count("simctl list --json"), 2)
        self.assertLess(calls.index("-showdestinations"), calls.index("RDP"))
        self.assertNotIn(" build\n", calls)


if __name__ == "__main__":
    unittest.main(verbosity=2)
