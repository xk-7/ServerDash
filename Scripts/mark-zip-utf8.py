#!/usr/bin/env python3
"""Mark ditto's UTF-8 ZIP names without repacking app data or AppleDouble."""

import os
import stat
import struct
import sys
import zipfile


UTF8 = 1 << 11
# Signature, general purpose flags, name length, extra length, [comment length].
CENTRAL = struct.Struct("<4s4xH18xHHH12x")
LOCAL = struct.Struct("<4s2xH18xHH")


def read_header(stream, offset, layout, signature):
    stream.seek(offset)
    magic, flags, length, *remaining = layout.unpack(stream.read(layout.size))
    name = stream.read(length)
    if magic != signature or len(name) != length or not name or b"\0" in name:
        raise ValueError("Invalid ZIP header or filename")
    return flags, name, stream.tell() + sum(remaining)


def mark_utf8(stream):
    # Let zipfile resolve the central directory and local offsets (including ZIP64).
    # Never scan for signatures, which can also occur inside the compressed data.
    edits = []
    with zipfile.ZipFile(stream) as archive:
        central = archive.start_dir
        for entry in archive.infolist():
            flags, name, following = read_header(stream, central, CENTRAL, b"PK\x01\x02")
            local_flags, local_name, _ = read_header(stream, entry.header_offset, LOCAL, b"PK\x03\x04")
            if (flags, name) != (local_flags, local_name):
                raise ValueError("ZIP local and central headers disagree")
            if not name.isascii() and not flags & UTF8:
                name.decode("utf-8", errors="strict")
                entry.comment.decode("utf-8", errors="strict")
                updated = struct.pack("<H", flags | UTF8)
                edits.extend(((central + 8, updated), (entry.header_offset + 6, updated)))
            central = following

        # Check for overlaps and corrupt entries before writing any changes.
        if archive.testzip() is not None:
            raise ValueError("Invalid ZIP contents")

    for offset, updated in edits:
        stream.seek(offset)
        stream.write(updated)


def main(path):
    # This tool only edits a freshly created, private staging output.
    fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "r+b") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError("Refusing to modify a linked or non-regular ZIP")
        mark_utf8(stream)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(f"Usage: {sys.argv[0]} <ditto-archive.zip>")
    try:
        main(sys.argv[1])
    except (OSError, ValueError, zipfile.BadZipFile, struct.error) as error:
        sys.exit(f"Cannot mark release ZIP as UTF-8: {error}")
