#!/bin/bash

set -euo pipefail

if [[ $# -ne 2 ]]; then
    echo "Usage: $0 <staging-directory> <relative-main-executable>" >&2
    exit 2
fi

staging="$1"
if [[ "${staging}" != /* || "${staging}" == */ || -L "${staging}" || ! -d "${staging}" ||
      "${staging}/" == */../* || "${staging}/" == */./* ]]; then
    echo "Invalid release staging directory: $1" >&2
    exit 2
fi
case "$2" in
    ServerDash.app/Contents/MacOS/ServerDash|ServerDashMobile.app/ServerDashMobile) ;;
    *) echo "Unexpected main executable path: $2" >&2; exit 2 ;;
esac

cd -P "${staging}"
main="./$2"
# Physical traversal also rejects a symlink anywhere along the executable's path.
found="$(find -P . -path "${main}" -type f -print)"
if [[ "${found}" != "${main}" ]]; then
    echo "Missing or linked main executable: ${staging}/$2" >&2
    exit 1
fi

# Keep any existing execute bit on helpers and framework binaries. The main
# executable may have lost all three bits, and the install guide is always data.
find -P . \
    -type d -exec chmod 0755 {} + -o \
    -type f ! -path './安装说明.md' \
        \( -path "${main}" -o -perm -0100 -o -perm -0010 -o -perm -0001 \) -exec chmod 0755 {} + -o \
    -type f -exec chmod 0644 {} +
