#!/usr/bin/env python3
"""Select first-party compiler warning lines without changing their log format."""

import argparse
from pathlib import PurePosixPath
import re


WARNING = re.compile(r'^\s*(.+?):[0-9]+(?::[0-9]+)?: warning:')
MACRO = re.compile(r'^@__swiftmacro_([0-9]+)(.+)\.swift$')
SOURCE_ROOTS = (
    ('Sources',), ('Tests',), ('MacUITests',), ('Native',),
    ('Mobile', 'Sources'), ('Mobile', 'Tests'),
)
SOURCE_SUFFIXES = {'.swift', '.m', '.mm', '.c', '.cc', '.cpp', '.h'}
MODULES = {
    'ServerDash', 'ServerDashTests', 'ServerDashMacQA', 'ServerDashMacQAUITests',
    'ServerDashMobile', 'ServerDashMobileTests',
}


def is_first_party_warning(line, root):
    match = WARNING.match(line)
    if not match:
        return False
    path = PurePosixPath(match.group(1).strip('"'))
    relative = path
    if path.is_absolute():
        try:
            relative = path.relative_to(PurePosixPath(root))
        except ValueError:
            relative = None
    if relative is not None and '..' not in relative.parts:
        if path.suffix in SOURCE_SUFFIXES and any(
            relative.parts[:len(prefix)] == prefix for prefix in SOURCE_ROOTS
        ):
            return True

    # Swift macro diagnostics can be bare names or live in a temporary directory.
    # The first length-prefixed identifier is the originating module, not a
    # source path or an arbitrary later occurrence of "ServerDash" in a symbol.
    macro = MACRO.match(path.name)
    return bool(macro and macro.group(2)[:int(macro.group(1))] in MODULES)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', required=True)
    parser.add_argument('log')
    args = parser.parse_args()
    with open(args.log, encoding='utf-8', errors='replace') as log:
        for line in log:
            if is_first_party_warning(line, args.root):
                print(line.rstrip('\r\n'))


if __name__ == '__main__':
    main()
