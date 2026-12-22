#!/usr/bin/env python3
"""Execute both workflow toolchain guards with local, controlled probe outputs."""

import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


WORKFLOW = Path(__file__).resolve().parents[1] / '.github/workflows/macos.yml'
IDENTITY = {
    'ImageVersion': '20261215.0602.1', 'RUNNER_ARCH': 'ARM64',
    'FIXTURE_XCODE_VERSION': '26.2', 'FIXTURE_XCODE_BUILD': '17C52',
    'FIXTURE_SWIFT': 'swift-driver version: 1.127.14.1 Apple Swift version 6.2.3 (swiftlang-6.2.3.3.21 clang-1700.6.3.2)',
    'FIXTURE_SDK_VERSION': '26.2', 'FIXTURE_SDK_BUILD': '25C57',
}
PROBES = [
    ['xcodebuild', '-version'], ['xcrun', 'swiftc', '--version'],
    ['xcrun', '--sdk', 'macosx', '--show-sdk-version'],
    ['xcrun', '--sdk', 'macosx', '--show-sdk-build-version'],
]


def verification_steps():
    # Extract only these named literal run blocks, not a general YAML parser.
    # Fail if their current structure changes instead of silently testing none.
    steps = {}
    lines = WORKFLOW.read_text().splitlines()
    job = None
    for index, line in enumerate(lines):
        match = re.fullmatch(r'  ([a-z-]+):', line)
        if match:
            job = match.group(1)
        if line != '      - name: Verify pinned Apple toolchain':
            continue
        assert lines[index + 1:index + 3] == ['        shell: bash', '        run: |']
        block = []
        for source in lines[index + 3:]:
            if source and not source.startswith('          '):
                break
            block.append(source[10:])
        assert job not in steps
        steps[job] = '\n'.join(block) + '\n'
    assert set(steps) == {'strict-tests', 'main-release-smoke'}
    return steps


class ToolchainContractTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='serverdash toolchain ')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        binary = self.root / 'bin'
        binary.mkdir()
        probe = '''#!/usr/bin/env python3
import json, os, pathlib, sys
command = [pathlib.Path(sys.argv[0]).name, *sys.argv[1:]]
with open(os.environ['FIXTURE_CALLS'], 'a') as log:
    log.write(json.dumps(command) + '\\n')
if command[0] == os.environ.get('FIXTURE_FAIL_TOOL'):
    print('fixture tool unavailable', file=sys.stderr)
    sys.exit(42)
if command == ['xcodebuild', '-version']:
    print('Xcode ' + os.environ['FIXTURE_XCODE_VERSION'])
    print('Build version ' + os.environ['FIXTURE_XCODE_BUILD'])
elif command == ['xcrun', 'swiftc', '--version']:
    print(os.environ['FIXTURE_SWIFT'])
elif command == ['xcrun', '--sdk', 'macosx', '--show-sdk-version']:
    print(os.environ['FIXTURE_SDK_VERSION'])
elif command == ['xcrun', '--sdk', 'macosx', '--show-sdk-build-version']:
    print(os.environ['FIXTURE_SDK_BUILD'])
else:
    sys.exit('unexpected probe: ' + repr(command))
'''
        for name in ('xcodebuild', 'xcrun'):
            path = binary / name
            path.write_text(probe)
            path.chmod(0o755)
        self.calls = self.root / 'calls.jsonl'
        self.env = {
            **os.environ, **IDENTITY, 'FIXTURE_FAIL_TOOL': '',
            'PATH': str(binary) + os.pathsep + os.environ['PATH'],
            'FIXTURE_CALLS': str(self.calls),
        }

    def run_guard(self, script, **changes):
        self.calls.write_text('')
        result = subprocess.run(
            ['bash', '-c', script], cwd=self.root, env={**self.env, **changes},
            capture_output=True, text=True, timeout=10,
        )
        return result, result.stdout + result.stderr

    def assert_identity_printed(self, output, changes):
        identity = {**IDENTITY, **changes}
        for value in (
            f"Runner image {identity['ImageVersion']} ({identity['RUNNER_ARCH']})",
            f"Xcode {identity['FIXTURE_XCODE_VERSION']}",
            f"Build version {identity['FIXTURE_XCODE_BUILD']}", identity['FIXTURE_SWIFT'],
            f"macOS SDK {identity['FIXTURE_SDK_VERSION']} ({identity['FIXTURE_SDK_BUILD']})",
        ):
            self.assertIn(value, output)

    def test_reviewed_image_and_pinned_toolchain_pass_both_jobs(self):
        for job, script in verification_steps().items():
            with self.subTest(job=job):
                result, output = self.run_guard(script)
                self.assertEqual(result.returncode, 0, output)
                self.assert_identity_printed(output, {})
                self.assertEqual([json.loads(s) for s in self.calls.read_text().splitlines()], PROBES)

    def test_each_identity_mismatch_still_fails_and_prints_measured_values(self):
        cases = [
            ('ImageVersion', '20260907.0337.1', 'Runner image'),
            ('ImageVersion', '20261123.0558.1', 'Runner image'),
            ('ImageVersion', '20261207.0585', 'Runner image'),
            ('ImageVersion', '20261207.0585.1', 'Runner image'),
            ('ImageVersion', '20261215.0602', 'Runner image'),
            ('ImageVersion', '20261215.0602.2', 'Runner image'),
            ('ImageVersion', '20261215.0569.1', 'Runner image'),
            ('ImageVersion', 'unreviewed-image', 'Runner image'),
            ('ImageVersion', '', 'Runner image'),
            ('RUNNER_ARCH', 'X64', 'Runner architecture'),
            ('FIXTURE_XCODE_VERSION', '26.3', 'Xcode version'),
            ('FIXTURE_XCODE_BUILD', '17C529', 'Xcode build'),
            ('FIXTURE_SWIFT', 'different compiler', 'Swift compiler'),
            ('FIXTURE_SDK_VERSION', '26.3', 'macOS SDK version'),
            ('FIXTURE_SDK_BUILD', '25C58', 'macOS SDK build'),
        ]
        for job, script in verification_steps().items():
            for key, value, label in cases:
                with self.subTest(job=job, field=key, value=value):
                    result, output = self.run_guard(script, **{key: value})
                    self.assertEqual(result.returncode, 1, output)
                    self.assertIn(label + ' mismatch:', output)
                    self.assert_identity_printed(output, {key: value})

    def test_mismatches_accumulate_instead_of_stopping_after_image(self):
        changes = {'ImageVersion': 'old', 'RUNNER_ARCH': 'X64', 'FIXTURE_SDK_BUILD': 'wrong'}
        for job, script in verification_steps().items():
            with self.subTest(job=job):
                result, output = self.run_guard(script, **changes)
                self.assertEqual(result.returncode, 1, output)
                for label in ('Runner image', 'Runner architecture', 'macOS SDK build'):
                    self.assertIn(label + ' mismatch:', output)

    def test_failed_tool_probe_cannot_pass(self):
        for job, script in verification_steps().items():
            for tool in ('xcodebuild', 'xcrun'):
                with self.subTest(job=job, tool=tool):
                    result, output = self.run_guard(script, FIXTURE_FAIL_TOOL=tool)
                    self.assertEqual(result.returncode, 42, output)


if __name__ == '__main__':
    unittest.main(verbosity=2)
