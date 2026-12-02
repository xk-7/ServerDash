#!/bin/bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DERIVED_DATA="${SERVERDASH_DERIVED_DATA:-${ROOT_DIR}/.build/concurrency-gate}"
LOG_FILE="${SERVERDASH_BUILD_LOG:-${DERIVED_DATA}/build.log}"
FIRST_PARTY_WARNINGS="${DERIVED_DATA}/first-party-warnings.txt"

PACKAGE_ARGS=(
    -skipPackagePluginValidation
    -onlyUsePackageVersionsFromResolvedFile
    -disableAutomaticPackageResolution
)
if [[ -n "${SERVERDASH_SOURCE_PACKAGES:-}" ]]; then
    PACKAGE_ARGS+=(-clonedSourcePackagesDirPath "${SERVERDASH_SOURCE_PACKAGES}")
fi
if [[ -n "${SERVERDASH_PACKAGE_CACHE:-}" ]]; then
    PACKAGE_ARGS+=(-packageCachePath "${SERVERDASH_PACKAGE_CACHE}")
fi

if [[ "${REUSE_BUILD:-0}" != "1" ]]; then
    rm -rf "${DERIVED_DATA}"
fi
mkdir -p "${DERIVED_DATA}"
mkdir -p "$(dirname "${LOG_FILE}")"
: >"${LOG_FILE}"
: >"${FIRST_PARTY_WARNINGS}"

"${ROOT_DIR}/Scripts/ensure-rdp-dependencies.sh" --verify-only >/dev/null 2>&1 || \
    "${ROOT_DIR}/Scripts/ensure-rdp-dependencies.sh" --quiet

set +e
xcodebuild \
    -project "${ROOT_DIR}/ServerDash.xcodeproj" \
    -scheme ServerDash \
    -configuration Debug \
    -destination "platform=macOS" \
    -derivedDataPath "${DERIVED_DATA}" \
    "${PACKAGE_ARGS[@]}" \
    CODE_SIGNING_ALLOWED=NO \
    COMPILER_INDEX_STORE_ENABLE=NO \
    SWIFT_STRICT_CONCURRENCY=complete \
    build-for-testing >"${LOG_FILE}" 2>&1
BUILD_STATUS=$?

if [[ ${BUILD_STATUS} -eq 0 ]]; then
    printf '\n=== ServerDashMacQA strict build-for-testing ===\n' >>"${LOG_FILE}"
    xcodebuild \
        -project "${ROOT_DIR}/ServerDash.xcodeproj" \
        -scheme ServerDashMacQA \
        -configuration Debug \
        -destination "platform=macOS" \
        -derivedDataPath "${DERIVED_DATA}" \
        "${PACKAGE_ARGS[@]}" \
        CODE_SIGNING_ALLOWED=NO \
        COMPILER_INDEX_STORE_ENABLE=NO \
        SWIFT_STRICT_CONCURRENCY=complete \
        build-for-testing >>"${LOG_FILE}" 2>&1
    BUILD_STATUS=$?
fi

if [[ ${BUILD_STATUS} -eq 0 ]]; then
    printf '\n=== ServerDashMobile strict build-for-testing ===\n' >>"${LOG_FILE}"
    xcodebuild \
        -project "${ROOT_DIR}/ServerDash.xcodeproj" \
        -scheme ServerDashMobile \
        -configuration Debug \
        -destination "generic/platform=iOS Simulator" \
        -derivedDataPath "${DERIVED_DATA}" \
        "${PACKAGE_ARGS[@]}" \
        CODE_SIGNING_ALLOWED=NO \
        COMPILER_INDEX_STORE_ENABLE=NO \
        build-for-testing >>"${LOG_FILE}" 2>&1
    BUILD_STATUS=$?
fi
set -e

if [[ ${BUILD_STATUS} -ne 0 ]]; then
    echo "Strict-concurrency app, Mac QA, or mobile build failed. Last 80 log lines:" >&2
    tail -80 "${LOG_FILE}" >&2
    exit ${BUILD_STATUS}
fi

python3 "${ROOT_DIR}/Scripts/first-party-warnings.py" \
    --root "${ROOT_DIR}" "${LOG_FILE}" | sort -u >"${FIRST_PARTY_WARNINGS}"

if [[ -s "${FIRST_PARTY_WARNINGS}" ]]; then
    echo "First-party compiler warnings found:" >&2
    cat "${FIRST_PARTY_WARNINGS}" >&2
    exit 1
fi

echo "Strict concurrency gate passed with zero first-party warnings."
awk '
    /: warning:/ {
        if ($0 ~ /\/Vendor\/SwiftTerm\//) swiftterm++
        else if ($0 ~ /\/Vendor\/ZIPFoundation\//) zipfoundation++
        else if ($0 ~ /\/(SourcePackages\/.*|Vendor\/)swift-nio-ssh\//) niossh++
        else if ($0 ~ /\/SourcePackages\/.*Citadel\// || $0 ~ /\/Vendor\/Citadel\//) citadel++
    }
    END {
        printf "Third-party warning instances in the Xcode log (informational): SwiftTerm=%d, ZIPFoundation=%d, NIOSSH=%d, Citadel=%d; FreeRDP/WinPR are recorded from the RDP bootstrap log.\n", swiftterm + 0, zipfoundation + 0, niossh + 0, citadel + 0
    }
' "${LOG_FILE}"
echo "Full log: ${LOG_FILE}"
