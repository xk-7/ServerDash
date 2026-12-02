#!/usr/bin/env python3
"""Exercise warning ownership and the strict build script without Xcode or RDP."""

import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


sys.dont_write_bytecode = True
SCRIPTS = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('warnings_filter', SCRIPTS / 'first-party-warnings.py')
warnings_filter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(warnings_filter)

# Direct, macro and vendor messages are taken from the recorded complete-mode
# mobile baseline. That baseline had no Mobile/Tests warning; the test-target
# diagnostic below is deliberately synthetic, using the same compiler grammar.
DIRECT = "Sources/MonitoringHistory.swift:639:37: warning: type 'ReferenceWritableKeyPath<MonitoringSampleRecord, Date>' does not conform to the 'Sendable' protocol; this is an error in the Swift 6 language mode"
MACRO = "@__swiftmacro_16ServerDashMobile0028MonitoringHistoryswift_IxAFhfMX637_23_9PredicatefMf_.swift:5:22: warning: type 'ReferenceWritableKeyPath<MonitoringSampleRecord, UUID>' does not conform to the 'Sendable' protocol; this is an error in the Swift 6 language mode"
VENDOR = "Vendor/SwiftTerm/Sources/SwiftTerm/Buffer.swift:1094:16: warning: static property 'n' is not concurrency-safe because it is nonisolated global shared mutable state; this is an error in the Swift 6 language mode"
MOBILE_TEST = 'Mobile/Tests/FixtureTests.swift:12:7: warning: synthetic unused variable'


class WarningOwnershipTests(unittest.TestCase):
    root = "/tmp/ServerDash [fixture] with space's"

    def test_baseline_direct_and_macro_diagnostics(self):
        for line in (DIRECT, self.root + '/' + DIRECT, MACRO, '/tmp/generated source/' + MACRO):
            with self.subTest(line=line):
                self.assertTrue(warnings_filter.is_first_party_warning(line, self.root))

    def test_all_first_party_roots_and_special_paths(self):
        for path in ('Sources/File.swift', 'Tests/Test.swift', 'MacUITests/UI.swift',
                     'Native/Bridge.mm', 'Native/Header.h', 'Native/Test.c',
                     'Native/Test.cc', 'Native/Test.cpp', 'Native/Test.m',
                     'Mobile/Sources/My File.swift', 'Mobile/Tests/Test.swift'):
            for prefix in ('', './', self.root + '/'):
                line = '"' + prefix + path + '":9:2: warning: deprecated API'
                with self.subTest(line=line):
                    self.assertTrue(warnings_filter.is_first_party_warning(line, self.root))

    def test_vendor_external_and_neighbour_paths_are_not_first_party(self):
        paths = (VENDOR, self.root + '/' + VENDOR,
                 'Vendor/Citadel/Sources/ServerDash.swift:3: warning: fixture',
                 self.root + '/.build/SourcePackages/checkouts/pkg/Sources/Foo.swift:3: warning: fixture',
                 '/tmp/other/Sources/Foo.swift:3: warning: fixture',
                 self.root + '-other/Sources/Foo.swift:3: warning: fixture',
                 'Sources/../Vendor/pkg/Source.swift:3: warning: fixture')
        for line in paths:
            with self.subTest(line=line):
                self.assertFalse(warnings_filter.is_first_party_warning(line, self.root))

    def test_macro_module_identity_not_symbol_substrings(self):
        for module in warnings_filter.MODULES:
            line = f'@__swiftmacro_{len(module)}{module}9FixturefMf_.swift:1:1: warning: fixture'
            self.assertTrue(warnings_filter.is_first_party_warning(line, self.root))
        for module in ('Citadel', 'OtherServerDash', 'ServerDashMobileDependency'):
            line = f'@__swiftmacro_{len(module)}{module}10ServerDashfMf_.swift:1:1: warning: fixture'
            self.assertFalse(warnings_filter.is_first_party_warning(line, self.root))

    def test_notes_errors_and_build_command_text_are_not_warnings(self):
        for line in (DIRECT.replace(': warning:', ': note:'),
                     DIRECT.replace(': warning:', ': error:'),
                     'echo "' + self.root + '/' + DIRECT + '"'):
            self.assertFalse(warnings_filter.is_first_party_warning(line, self.root))


class GateContractTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='serverdash-concurrency-tests-')
        self.addCleanup(self.temporary.cleanup)
        base = Path(self.temporary.name)
        self.root = base / "repo [fixture] with space's"
        scripts = self.root / 'Scripts'
        scripts.mkdir(parents=True)
        for name in ('check-app-concurrency.sh', 'first-party-warnings.py'):
            shutil.copyfile(SCRIPTS / name, scripts / name)
        ensure = scripts / 'ensure-rdp-dependencies.sh'
        ensure.write_text('#!/bin/bash\nexit "${STUB_RDP_STATUS:-0}"\n')
        ensure.chmod(0o755)
        binary = base / 'bin'
        binary.mkdir()
        xcodebuild = binary / 'xcodebuild'
        xcodebuild.write_text('''#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
scheme = args[args.index('-scheme') + 1]
with open(os.environ['STUB_CALLS'], 'a') as log:
    log.write(json.dumps(args) + '\\n')
print('Current build: ' + scheme)
for line in json.loads(os.environ.get('STUB_WARNINGS', '{}')).get(scheme, []):
    print(line)
sys.exit(int(os.environ.get('STUB_FAILURE_STATUS', '65'))
         if scheme == os.environ.get('STUB_FAIL_SCHEME') else 0)
''')
        xcodebuild.chmod(0o755)
        self.derived = base / 'derived data'
        self.derived.mkdir()
        self.log = base / 'logs' / 'build log.txt'
        self.log.parent.mkdir()
        self.calls = base / 'calls.jsonl'
        self.env = {
            **os.environ, 'PATH': str(binary) + os.pathsep + os.environ['PATH'],
            'REUSE_BUILD': '1', 'SERVERDASH_DERIVED_DATA': str(self.derived),
            'SERVERDASH_BUILD_LOG': str(self.log), 'STUB_CALLS': str(self.calls),
            'STUB_WARNINGS': '{}', 'STUB_FAIL_SCHEME': '', 'STUB_RDP_STATUS': '0',
            'SERVERDASH_SOURCE_PACKAGES': str(base / 'package sources'),
            'SERVERDASH_PACKAGE_CACHE': str(base / 'package cache'),
        }

    def run_gate(self, **overrides):
        self.calls.write_text('')
        self.log.write_text('OLD RUN\n' + DIRECT + '\n')
        (self.derived / 'first-party-warnings.txt').write_text('OLD WARNING\n')
        result = subprocess.run(
            ['bash', str(self.root / 'Scripts/check-app-concurrency.sh')],
            env={**self.env, **overrides}, text=True, capture_output=True, timeout=20,
        )
        calls = [json.loads(line) for line in self.calls.read_text().splitlines()]
        self.assertNotIn('OLD RUN', self.log.read_text())
        self.assertNotIn('OLD WARNING', (self.derived / 'first-party-warnings.txt').read_text())
        return result, calls

    def test_all_three_compile_only_steps_and_fresh_log(self):
        result, calls = self.run_gate(STUB_WARNINGS=json.dumps({'ServerDashMobile': [str(self.root) + '/' + VENDOR]}))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([c[c.index('-scheme') + 1] for c in calls],
                         ['ServerDash', 'ServerDashMacQA', 'ServerDashMobile'])
        for call in calls:
            self.assertEqual(call[-1], 'build-for-testing')
            self.assertIn('CODE_SIGNING_ALLOWED=NO', call)
            self.assertEqual(call[call.index('-configuration') + 1], 'Debug')
            self.assertEqual(call[call.index('-clonedSourcePackagesDirPath') + 1], self.env['SERVERDASH_SOURCE_PACKAGES'])
            self.assertEqual(call[call.index('-packageCachePath') + 1], self.env['SERVERDASH_PACKAGE_CACHE'])
        self.assertEqual(calls[-1][calls[-1].index('-destination') + 1], 'generic/platform=iOS Simulator')
        self.assertFalse(any(arg.startswith('SWIFT_') for arg in calls[-1]))
        self.assertEqual((self.derived / 'first-party-warnings.txt').read_text(), '')
        self.assertIn('zero first-party warnings', result.stdout)

    def test_direct_macro_and_mobile_test_warnings_fail_the_gate(self):
        for scheme, warning in (('ServerDash', DIRECT), ('ServerDashMobile', MACRO),
                                ('ServerDashMobile', '/tmp/generated space/' + MACRO),
                                ('ServerDashMobile', MOBILE_TEST)):
            with self.subTest(scheme=scheme, warning=warning):
                result, calls = self.run_gate(STUB_WARNINGS=json.dumps({scheme: [warning, warning]}))
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertEqual(len(calls), 3)
                self.assertEqual((self.derived / 'first-party-warnings.txt').read_text(), warning + '\n')

    def test_build_failures_preserve_exit_status_and_stop_later_schemes(self):
        for index, scheme in enumerate(('ServerDash', 'ServerDashMacQA', 'ServerDashMobile')):
            with self.subTest(scheme=scheme):
                status = 41 + index
                result, calls = self.run_gate(STUB_FAIL_SCHEME=scheme, STUB_FAILURE_STATUS=str(status))
                self.assertEqual(result.returncode, status)
                self.assertEqual(len(calls), index + 1)
                self.assertNotIn('gate passed', result.stdout)

    def test_bootstrap_failure_cannot_leave_old_build_evidence(self):
        result, calls = self.run_gate(STUB_RDP_STATUS='7')
        self.assertEqual(result.returncode, 7)
        self.assertEqual(calls, [])
        self.assertEqual(self.log.read_text(), '')


if __name__ == '__main__':
    unittest.main(verbosity=2)
