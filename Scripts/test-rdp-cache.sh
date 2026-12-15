#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ENSURE="$ROOT/Scripts/ensure-rdp-dependencies.sh"
BUILDER="$ROOT/Scripts/build-rdp-dependencies.sh"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/serverdash-rdp-cache-tests.XXXXXX")"

cleanup() {
    rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_equal() {
    local expected="$1"
    local actual="$2"
    local message="$3"
    [[ "$actual" == "$expected" ]] || fail "$message (expected '$expected', got '$actual')"
}

assert_exists() {
    [[ -e "$1" || -L "$1" ]] || fail "$2 ($1)"
}

assert_missing() {
    [[ ! -e "$1" && ! -L "$1" ]] || fail "$2 ($1)"
}

assert_artifact_payload_only() {
    local artifact="$1"
    local entries

    entries="$(find "$artifact" -mindepth 1 -maxdepth 1 -print \
        | sed 's#.*/##' \
        | LC_ALL=C sort \
        | paste -sd, -)"
    assert_equal \
        "Headers,ServerDashRDP.xcframework,build-manifest.json" \
        "$entries" \
        "cache artifact contains files outside the immutable payload"
}

assert_usage_record() {
    local cache="$1"
    local key="$2"
    local value

    assert_exists "$cache/usage/$key" "cache usage sidecar was not published"
    value="$(cat "$cache/usage/$key")"
    case "$value" in
        ''|*[!0-9]*) fail "cache usage sidecar is not a Unix timestamp ($cache/usage/$key)" ;;
    esac
}

assert_no_usage_staging_files() {
    local cache="$1"

    if find "$cache/usage" -maxdepth 1 -name '.last-used.*' -print | grep -q .; then
        fail "cache usage directory contains an unpublished staging file"
    fi
}

assert_cache_owned() {
    local cache="$1"
    assert_exists "$cache/.serverdash-rdp-cache-v1" "cache ownership marker was not created"
    assert_equal \
        "com.serverdash.app.native-rdp-cache-v1" \
        "$(cat "$cache/.serverdash-rdp-cache-v1")" \
        "cache ownership marker has unexpected content"
}

FAKE_BUILDER="$TEST_ROOT/fake-builder.sh"
FAKE_LIPO="$TEST_ROOT/fake-lipo.sh"
BUILD_COUNTER="$TEST_ROOT/build-counter"

cat > "$FAKE_BUILDER" <<'EOF'
#!/bin/bash
set -euo pipefail

if [[ "${FAKE_EXPECT_SANITIZED_ENV:-0}" == "1" ]]; then
    for variable_name in \
        DRIVERKIT_DEPLOYMENT_TARGET \
        IPHONEOS_DEPLOYMENT_TARGET \
        TVOS_DEPLOYMENT_TARGET \
        WATCHOS_DEPLOYMENT_TARGET \
        XROS_DEPLOYMENT_TARGET \
        XCODE_DEVELOPER_DIR_PATH \
        SWIFT_DEBUG_INFORMATION_FORMAT \
        SWIFT_DEBUG_INFORMATION_VERSION; do
        if [[ -n "${!variable_name+x}" ]]; then
            printf 'inherited Xcode variable was not removed: %s\n' "$variable_name" >&2
            exit 43
        fi
    done
    [[ "${MACOSX_DEPLOYMENT_TARGET:-}" == "14.0" ]] || exit 44
fi

printf '%s\n' "$$" >> "$FAKE_BUILD_COUNTER"
if [[ "${FAKE_BUILD_DELAY:-0}" != "0" ]]; then
    sleep "$FAKE_BUILD_DELAY"
fi

mkdir -p \
    "$RDP_OUTPUT_DIR/ServerDashRDP.xcframework/macos-arm64_x86_64/Headers" \
    "$RDP_OUTPUT_DIR/universal/Headers/freerdp3/freerdp" \
    "$RDP_OUTPUT_DIR/universal/Headers/winpr3/winpr" \
    "$RDP_OUTPUT_DIR/universal/Headers/openssl"

# Deliberately leave a partial output so failure cleanup and publication are tested.
if [[ "${FAKE_BUILD_FAIL:-0}" == "1" ]]; then
    printf 'partial' > "$RDP_OUTPUT_DIR/ServerDashRDP.xcframework/partial"
    exit 42
fi

# Each fixture archive line is "<arch>:<string>"; the fake lipo returns one
# architecture's strings for -thin, standing in for a universal static archive.
FIXTURE_ARCHIVE="$RDP_OUTPUT_DIR/ServerDashRDP.xcframework/macos-arm64_x86_64/libServerDashRDP.a"
: > "$FIXTURE_ARCHIVE"
for fixture_arch in arm64 x86_64; do
    fixture_freerdp="$FAKE_FREERDP_VERSION"
    fixture_openssl="$FAKE_OPENSSL_VERSION"
    if [[ "${FAKE_STALE_ARCH:-}" == "$fixture_arch" || "${FAKE_STALE_ARCH:-}" == "all" ]]; then
        fixture_freerdp="$FAKE_OLD_FREERDP_VERSION"
        fixture_openssl="$FAKE_OLD_OPENSSL_VERSION"
    fi
    printf '%s:fixture archive\n%s:%s\n%s:OpenSSL %s 1 Jan 2026\n' \
        "$fixture_arch" "$fixture_arch" "$fixture_freerdp" "$fixture_arch" "$fixture_openssl" >> "$FIXTURE_ARCHIVE"
done
if [[ "${FAKE_PAYLOAD_LEAK:-0}" == "1" ]]; then
    printf 'arm64:machine-local /Users/fixture/cache/.staging.bad/build path\n' >> "$FIXTURE_ARCHIVE"
fi
cat > "$RDP_OUTPUT_DIR/ServerDashRDP.xcframework/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>AvailableLibraries</key>
    <array>
        <dict>
            <key>HeadersPath</key>
            <string>Headers</string>
            <key>LibraryIdentifier</key>
            <string>macos-arm64_x86_64</string>
            <key>LibraryPath</key>
            <string>libServerDashRDP.a</string>
            <key>SupportedArchitectures</key>
            <array>
                <string>arm64</string>
                <string>x86_64</string>
            </array>
            <key>SupportedPlatform</key>
            <string>macos</string>
        </dict>
    </array>
</dict>
</plist>
PLIST
printf 'fixture\n' > "$RDP_OUTPUT_DIR/universal/Headers/freerdp3/freerdp/freerdp.h"
printf 'fixture\n' > "$RDP_OUTPUT_DIR/universal/Headers/winpr3/winpr/wtypes.h"
printf 'fixture\n' > "$RDP_OUTPUT_DIR/universal/Headers/openssl/ssl.h"
header_freerdp="$FAKE_FREERDP_VERSION"
header_openssl="$FAKE_OPENSSL_VERSION"
if [[ "${FAKE_STALE_HEADERS:-0}" == "1" ]]; then
    header_freerdp="$FAKE_OLD_FREERDP_VERSION"
    header_openssl="$FAKE_OLD_OPENSSL_VERSION"
fi
printf '#define FREERDP_VERSION_FULL "%s"\n' "$header_freerdp" > "$RDP_OUTPUT_DIR/universal/Headers/freerdp3/freerdp/version.h"
printf '#define WINPR_VERSION_FULL "%s"\n' "$header_freerdp" > "$RDP_OUTPUT_DIR/universal/Headers/winpr3/winpr/version.h"
printf '# define OPENSSL_VERSION_STR "%s"\n# define OPENSSL_FULL_VERSION_STR "%s"\n' \
    "$header_openssl" "$header_openssl" > "$RDP_OUTPUT_DIR/universal/Headers/openssl/opensslv.h"
EOF

cat > "$FAKE_LIPO" <<'EOF'
#!/bin/bash
set -euo pipefail
if [[ "$1" == "-archs" && $# -eq 2 && -s "$2" ]]; then
    printf '%s\n' "${FAKE_LIPO_ARCHITECTURES:-x86_64 arm64}"
    exit 0
fi
# <archive> -thin <arch> -output <path>
[[ $# -eq 5 && -s "$1" && "$2" == "-thin" && "$4" == "-output" ]]
grep "^$3:" "$1" | sed "s/^$3://" > "$5"
[[ -s "$5" ]]
EOF

chmod +x "$FAKE_BUILDER" "$FAKE_LIPO"
: > "$BUILD_COUNTER"

pinned_manifest_version() {
    awk -v prefix="$1-" 'index($2, prefix) == 1 && $2 ~ /\.tar\.gz$/ {
        version = substr($2, length(prefix) + 1); sub(/\.tar\.gz$/, "", version); print version
    }' "$ROOT/Vendor/RDP/dependencies.sha256"
}

PINNED_FREERDP_VERSION="$(pinned_manifest_version freerdp)"
PINNED_OPENSSL_VERSION="$(pinned_manifest_version openssl)"
PINNED_CMAKE_VERSION="$(awk '$2 ~ /^cmake-.*-macos-universal\.tar\.gz$/ {
    version = $2; sub(/^cmake-/, "", version); sub(/-macos-universal\.tar\.gz$/, "", version); print version
}' "$ROOT/Vendor/RDP/dependencies.sha256")"
[[ "$PINNED_FREERDP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "manifest does not pin one FreeRDP release"
[[ "$PINNED_OPENSSL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "manifest does not pin one OpenSSL release"
[[ -n "$PINNED_CMAKE_VERSION" ]] || fail "manifest does not pin the CMake build tool"

# The source builder must build exactly the releases whose hashes are pinned.
assert_equal "RDP_FREERDP_VERSION=\"$PINNED_FREERDP_VERSION\"" \
    "$(grep -E '^RDP_FREERDP_VERSION=' "$BUILDER")" "builder FreeRDP release differs from the manifest"
assert_equal "RDP_OPENSSL_VERSION=\"$PINNED_OPENSSL_VERSION\"" \
    "$(grep -E '^RDP_OPENSSL_VERSION=' "$BUILDER")" "builder OpenSSL release differs from the manifest"
assert_equal "RDP_CMAKE_VERSION=\"$PINNED_CMAKE_VERSION\"" \
    "$(grep -E '^RDP_CMAKE_VERSION=' "$BUILDER")" "builder CMake release differs from the manifest"

# Superseded releases model stale caches and relabelled libraries.
export FAKE_FREERDP_VERSION="$PINNED_FREERDP_VERSION"
export FAKE_OPENSSL_VERSION="$PINNED_OPENSSL_VERSION"
export FAKE_OLD_FREERDP_VERSION="3.31.0"
export FAKE_OLD_OPENSSL_VERSION="3.5.8"
[[ "$FAKE_OLD_FREERDP_VERSION" != "$FAKE_FREERDP_VERSION" ]] || fail "stale FreeRDP fixture must differ from the pinned release"
[[ "$FAKE_OLD_OPENSSL_VERSION" != "$FAKE_OPENSSL_VERSION" ]] || fail "stale OpenSSL fixture must differ from the pinned release"

# Mirrors ensure-rdp-dependencies.sh tree_sha256 so tests can forge a payload
# whose manifest hashes are self-consistent but whose libraries are stale.
fixture_tree_sha256() {
    (
        cd "$1"
        find . -type f -exec shasum -a 256 {} + \
            | awk '{
                hash = substr($0, 1, 64)
                path = substr($0, 67)
                if (substr(path, 1, 1) == "*") {
                    path = substr(path, 2)
                }
                print path "\t" hash
            }' \
            | LC_ALL=C sort
    ) | shasum -a 256 | awk '{ print $1 }'
}

rehash_artifact_manifest() {
    local artifact="$1"
    local manifest="$artifact/build-manifest.json"
    local archive="$artifact/ServerDashRDP.xcframework/macos-arm64_x86_64/libServerDashRDP.a"
    /usr/bin/plutil -replace archiveSHA256 -string "$(shasum -a 256 "$archive" | awk '{ print $1 }')" "$manifest"
    /usr/bin/plutil -replace xcframeworkSHA256 -string "$(fixture_tree_sha256 "$artifact/ServerDashRDP.xcframework")" "$manifest"
    /usr/bin/plutil -replace headersSHA256 -string "$(fixture_tree_sha256 "$artifact/Headers")" "$manifest"
    /usr/bin/plutil -convert json "$manifest"
}

run_ensure() {
    local cache="$1"
    local worktree="$2"
    local toolchain="$3"
    shift 3
    env \
        SERVERDASH_RDP_CACHE_DIR="$cache" \
        _SERVERDASH_RDP_WORKTREE_DIR="$worktree" \
        _SERVERDASH_RDP_BUILDER="$FAKE_BUILDER" \
        _SERVERDASH_RDP_LIPO="$FAKE_LIPO" \
        _SERVERDASH_RDP_TEST_TOOLCHAIN_FINGERPRINT="$toolchain" \
        FAKE_BUILD_COUNTER="$BUILD_COUNTER" \
        /bin/bash "$ENSURE" "$@"
}

cache_key() {
    local toolchain="$1"
    env \
        _SERVERDASH_RDP_BUILDER="$FAKE_BUILDER" \
        _SERVERDASH_RDP_TEST_TOOLCHAIN_FINGERPRINT="$toolchain" \
        /bin/bash "$ENSURE" --print-key
}

build_count() {
    wc -l < "$BUILD_COUNTER" | tr -d '[:space:]'
}

artifact_count() {
    local cache="$1"
    local count=0
    local artifact
    for artifact in "$cache/artifacts"/*; do
        if [[ -d "$artifact" || -L "$artifact" ]]; then
            count=$((count + 1))
        fi
    done
    printf '%s\n' "$count"
}

CACHE="$TEST_ROOT/cache"
WORKTREE="$TEST_ROOT/worktree-rdp"
KEY_V1="$(cache_key fixture-v1)"
KEY_V2="$(cache_key fixture-v2)"
[[ "$KEY_V1" != "$KEY_V2" ]] || fail "toolchain fingerprint must affect the content key"

# Diagnostic mode must not create cache or worktree state.
READ_ONLY_CACHE="$TEST_ROOT/read-only-cache"
READ_ONLY_WORKTREE="$TEST_ROOT/read-only-worktree"
if run_ensure "$READ_ONLY_CACHE" "$READ_ONLY_WORKTREE" read-only --verify-only --quiet >/dev/null 2>&1; then
    fail "verify-only unexpectedly accepted a missing cache"
fi
assert_missing "$READ_ONLY_CACHE" "verify-only created the cache root"
assert_missing "$READ_ONLY_WORKTREE" "verify-only created worktree links"

# An unrelated non-empty directory can never be adopted as a cache root, and
# the lower-level producer refuses an unowned output directory before download.
UNOWNED_CACHE="$TEST_ROOT/unowned-cache"
mkdir -p "$UNOWNED_CACHE"
printf 'keep\n' > "$UNOWNED_CACHE/sentinel"
if run_ensure "$UNOWNED_CACHE" "$TEST_ROOT/unowned-worktree" unowned --quiet >/dev/null 2>&1; then
    fail "unowned non-empty cache root was accepted"
fi
assert_exists "$UNOWNED_CACHE/sentinel" "cache root rejection removed an unrelated file"
assert_missing "$UNOWNED_CACHE/artifacts" "cache root rejection created managed directories"

UNOWNED_OUTPUT="$TEST_ROOT/unowned-output"
mkdir -p "$UNOWNED_OUTPUT"
printf 'keep\n' > "$UNOWNED_OUTPUT/sentinel"
if env \
    RDP_BUILD_ROOT="$TEST_ROOT/builder-guard-build" \
    RDP_DOWNLOAD_CACHE="$TEST_ROOT/builder-guard-downloads" \
    RDP_OUTPUT_DIR="$UNOWNED_OUTPUT" \
    /bin/bash "$BUILDER" >/dev/null 2>&1; then
    fail "lower-level builder accepted an unowned output directory"
fi
assert_exists "$UNOWNED_OUTPUT/sentinel" "builder guard removed an unrelated file"

# An interrupted download must remove its private temporary and must never
# publish a partial archive into the shared, manifest-addressed download set.
INTERRUPTED_BUILD="$TEST_ROOT/interrupted-builder"
INTERRUPTED_DOWNLOADS="$TEST_ROOT/interrupted-downloads"
INTERRUPTED_OUTPUT="$TEST_ROOT/interrupted-output"
FAKE_CURL_DIRECTORY="$TEST_ROOT/interrupted-curl-bin"
mkdir -p "$FAKE_CURL_DIRECTORY"
cat > "$FAKE_CURL_DIRECTORY/curl" <<'EOF'
#!/bin/bash
set -euo pipefail
output=""
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "--output" && $# -ge 2 ]]; then
        output="$2"
        shift 2
    else
        shift
    fi
done
[[ -n "$output" ]]
printf 'interrupted archive bytes\n' > "$output"
exit 56
EOF
chmod +x "$FAKE_CURL_DIRECTORY/curl"
if env \
    PATH="$FAKE_CURL_DIRECTORY:$PATH" \
    RDP_BUILD_ROOT="$INTERRUPTED_BUILD" \
    RDP_DOWNLOAD_CACHE="$INTERRUPTED_DOWNLOADS" \
    RDP_OUTPUT_DIR="$INTERRUPTED_OUTPUT" \
    /bin/bash "$BUILDER" >/dev/null 2>&1; then
    fail "interrupted dependency download unexpectedly succeeded"
fi
if find "$INTERRUPTED_DOWNLOADS" -maxdepth 1 \
    \( -name '*.tar.gz' -o -name '.*.download.*' \) -print | grep -q .; then
    fail "interrupted dependency download left a partial or published archive"
fi

# Cold build publishes a JSON manifest, materializes only consumer links, and
# strips the unrelated platform settings inherited by an Xcode pre-action.
FAKE_EXPECT_SANITIZED_ENV=1 \
DRIVERKIT_DEPLOYMENT_TARGET=20.4 \
IPHONEOS_DEPLOYMENT_TARGET=18.0 \
TVOS_DEPLOYMENT_TARGET=15.6 \
WATCHOS_DEPLOYMENT_TARGET=8.7 \
XROS_DEPLOYMENT_TARGET=1.3 \
XCODE_DEVELOPER_DIR_PATH=relative-invalid-path \
SWIFT_DEBUG_INFORMATION_FORMAT=dwarf \
SWIFT_DEBUG_INFORMATION_VERSION=5 \
MACOSX_DEPLOYMENT_TARGET=10.13 \
    run_ensure "$CACHE" "$WORKTREE" fixture-v1 --quiet
assert_equal "1" "$(build_count)" "cold cache did not build exactly once"
assert_exists "$CACHE/artifacts/$KEY_V1/build-manifest.json" "manifest was not published"
assert_exists "$WORKTREE/ServerDashRDP.xcframework" "XCFramework link was not materialized"
assert_exists "$WORKTREE/universal/Headers" "header link was not materialized"
assert_exists "$WORKTREE/build-manifest.json" "manifest link was not materialized"
assert_equal "$KEY_V1" "$(/usr/bin/plutil -extract cacheKey raw -o - "$CACHE/artifacts/$KEY_V1/build-manifest.json")" "manifest cache key is wrong"
assert_equal "$PINNED_FREERDP_VERSION" "$(/usr/bin/plutil -extract freerdpVersion raw -o - "$CACHE/artifacts/$KEY_V1/build-manifest.json")" "manifest FreeRDP version is wrong"
assert_equal "$PINNED_OPENSSL_VERSION" "$(/usr/bin/plutil -extract opensslVersion raw -o - "$CACHE/artifacts/$KEY_V1/build-manifest.json")" "manifest OpenSSL version is wrong"
assert_artifact_payload_only "$CACHE/artifacts/$KEY_V1"
assert_usage_record "$CACHE" "$KEY_V1"
assert_no_usage_staging_files "$CACHE"
run_ensure "$CACHE" "$WORKTREE" fixture-v1 --verify-only --quiet

# A cache hit must skip the builder, even when that builder would fail if invoked.
FAKE_BUILD_FAIL=1 run_ensure "$CACHE" "$WORKTREE" fixture-v1 --quiet
assert_equal "1" "$(build_count)" "cache hit invoked the builder"

# Removing local links must be repaired without rebuilding the cached payload.
rm -rf "$WORKTREE"
run_ensure "$CACHE" "$WORKTREE" fixture-v1 --quiet
assert_cache_owned "$CACHE"
assert_equal "1" "$(build_count)" "link repair rebuilt the cached payload"
assert_exists "$WORKTREE/ServerDashRDP.xcframework" "link repair did not restore the XCFramework"

# Payload corruption must be detected and rebuilt.
printf 'corrupt\n' >> "$CACHE/artifacts/$KEY_V1/ServerDashRDP.xcframework/macos-arm64_x86_64/libServerDashRDP.a"
if run_ensure "$CACHE" "$WORKTREE" fixture-v1 --verify-only --quiet >/dev/null 2>&1; then
    fail "verify-only accepted a corrupted archive"
fi
run_ensure "$CACHE" "$WORKTREE" fixture-v1 --quiet
assert_equal "2" "$(build_count)" "corrupted cache was not rebuilt"
assert_artifact_payload_only "$CACHE/artifacts/$KEY_V1"
assert_usage_record "$CACHE" "$KEY_V1"
run_ensure "$CACHE" "$WORKTREE" fixture-v1 --verify-only --quiet

# Force mode always runs the source builder and leaves a fully verified entry.
run_ensure "$CACHE" "$WORKTREE" fixture-v1 --force-source-build --quiet
assert_equal "3" "$(build_count)" "force mode did not invoke the builder"
run_ensure "$CACHE" "$WORKTREE" fixture-v1 --verify-only --quiet

# Extra artifact entries and symlink substitutions must invalidate the otherwise
# correctly hashed payload rather than remaining eligible for a cache hit.
printf 'unexpected\n' > "$CACHE/artifacts/$KEY_V1/.last-used"
if run_ensure "$CACHE" "$WORKTREE" fixture-v1 --verify-only --quiet >/dev/null 2>&1; then
    fail "verify-only accepted an extra artifact entry"
fi
run_ensure "$CACHE" "$WORKTREE" fixture-v1 --quiet
assert_equal "4" "$(build_count)" "extra artifact entry did not trigger a rebuild"
assert_artifact_payload_only "$CACHE/artifacts/$KEY_V1"

# A failed builder may not publish a final entry or leave a staging directory.
FAILED_KEY="$(cache_key fixture-failure)"
FAILED_BUILD_LOG="$TEST_ROOT/failed-build.log"
if FAKE_BUILD_FAIL=1 run_ensure "$CACHE" "$TEST_ROOT/failure-worktree" fixture-failure --quiet >"$FAILED_BUILD_LOG" 2>&1; then
    fail "failing builder unexpectedly succeeded"
fi
if ! grep -Fq './Scripts/macos-dev.sh bootstrap' "$FAILED_BUILD_LOG"; then
    fail "failed source build did not provide the documented repair command"
fi
assert_missing "$CACHE/artifacts/$FAILED_KEY" "failed build published a cache entry"
assert_missing "$CACHE/usage/$FAILED_KEY" "failed build published a cache usage sidecar"
if find "$CACHE" -maxdepth 1 -name ".staging.$FAILED_KEY.*" -print | grep -q .; then
    fail "failed build left a staging directory"
fi

# A freshly built payload with a machine-local prefix must fail before publish.
LEAKED_KEY="$(cache_key fixture-leaked-prefix)"
if FAKE_PAYLOAD_LEAK=1 run_ensure "$CACHE" "$TEST_ROOT/leaked-worktree" fixture-leaked-prefix --quiet >/dev/null 2>&1; then
    fail "machine-local build path was published in a cache payload"
fi
assert_missing "$CACHE/artifacts/$LEAKED_KEY" "path-leaking build published a cache entry"
assert_missing "$CACHE/usage/$LEAKED_KEY" "path-leaking build published a usage sidecar"

# Two simultaneous requests for one key must serialize into one build.
CONCURRENT_CACHE="$TEST_ROOT/concurrent-cache"
CONCURRENT_COUNTER="$TEST_ROOT/concurrent-counter"
: > "$CONCURRENT_COUNTER"
env SERVERDASH_RDP_CACHE_DIR="$CONCURRENT_CACHE" _SERVERDASH_RDP_WORKTREE_DIR="$TEST_ROOT/concurrent-a" \
    _SERVERDASH_RDP_BUILDER="$FAKE_BUILDER" _SERVERDASH_RDP_LIPO="$FAKE_LIPO" \
    _SERVERDASH_RDP_TEST_TOOLCHAIN_FINGERPRINT=concurrent FAKE_BUILD_COUNTER="$CONCURRENT_COUNTER" \
    FAKE_BUILD_DELAY=1 /bin/bash "$ENSURE" --quiet &
PID_A=$!
env SERVERDASH_RDP_CACHE_DIR="$CONCURRENT_CACHE" _SERVERDASH_RDP_WORKTREE_DIR="$TEST_ROOT/concurrent-b" \
    _SERVERDASH_RDP_BUILDER="$FAKE_BUILDER" _SERVERDASH_RDP_LIPO="$FAKE_LIPO" \
    _SERVERDASH_RDP_TEST_TOOLCHAIN_FINGERPRINT=concurrent FAKE_BUILD_COUNTER="$CONCURRENT_COUNTER" \
    FAKE_BUILD_DELAY=1 /bin/bash "$ENSURE" --quiet &
PID_B=$!
wait "$PID_A"
wait "$PID_B"
assert_equal "1" "$(wc -l < "$CONCURRENT_COUNTER" | tr -d '[:space:]')" "concurrent ensure calls built more than once"

# Active worktree leases prevent a third concurrent toolchain cache from
# deleting payloads still referenced by an ongoing Xcode build.
run_ensure "$CACHE" "$TEST_ROOT/worktree-v2" fixture-v2 --quiet
sleep 1
run_ensure "$CACHE" "$WORKTREE" fixture-v1 --quiet
sleep 1
KEY_V3="$(cache_key fixture-v3)"
run_ensure "$CACHE" "$TEST_ROOT/worktree-v3" fixture-v3 --quiet
assert_equal "3" "$(artifact_count "$CACHE")" "active worktree lease did not preserve all referenced artifacts"
assert_exists "$CACHE/artifacts/$KEY_V2" "actively referenced cache was pruned"

# Once a prior worktree disappears, maintenance drops its stale lease and
# returns to the current payload plus the most recently used prior payload.
rm -rf "$TEST_ROOT/worktree-v2"
run_ensure "$CACHE" "$TEST_ROOT/worktree-v3" fixture-v3 --quiet
assert_equal "2" "$(artifact_count "$CACHE")" "cache retention did not keep exactly two artifacts"
assert_exists "$CACHE/artifacts/$KEY_V1" "most recently used prior artifact was pruned"
assert_exists "$CACHE/artifacts/$KEY_V3" "current artifact was pruned"
assert_missing "$CACHE/artifacts/$KEY_V2" "older artifact was retained"
assert_usage_record "$CACHE" "$KEY_V1"
assert_usage_record "$CACHE" "$KEY_V3"
assert_missing "$CACHE/usage/$KEY_V2" "pruned artifact retained its usage sidecar"
assert_artifact_payload_only "$CACHE/artifacts/$KEY_V1"
assert_artifact_payload_only "$CACHE/artifacts/$KEY_V3"
assert_no_usage_staging_files "$CACHE"

# A stale lease for the current cache key is removed even when there are no
# older artifacts that require reference checks during pruning.
STALE_CURRENT_WORKTREE="$TEST_ROOT/stale-current-worktree"
run_ensure "$CACHE" "$STALE_CURRENT_WORKTREE" fixture-v3 --quiet
STALE_CURRENT_LEASE_ID="$(printf '%s' "$STALE_CURRENT_WORKTREE" | shasum -a 256 | awk '{ print $1 }')"
assert_exists "$CACHE/leases/$STALE_CURRENT_LEASE_ID.json" "current-key worktree lease was not recorded"
rm -rf "$STALE_CURRENT_WORKTREE"
run_ensure "$CACHE" "$TEST_ROOT/worktree-v3" fixture-v3 --quiet
assert_missing "$CACHE/leases/$STALE_CURRENT_LEASE_ID.json" "stale current-key lease was retained"

# Bootstrap-only edits are informational and must not change the native cache key.
KEY_TEST_REPO="$TEST_ROOT/key-test-repo"
mkdir -p "$KEY_TEST_REPO/Scripts" "$KEY_TEST_REPO/Vendor/RDP"
cp "$ENSURE" "$KEY_TEST_REPO/Scripts/ensure-rdp-dependencies.sh"
cp "$FAKE_BUILDER" "$KEY_TEST_REPO/Scripts/build-rdp-dependencies.sh"
cp "$ROOT/Vendor/RDP/dependencies.sha256" "$KEY_TEST_REPO/Vendor/RDP/dependencies.sha256"
KEY_BEFORE="$(env _SERVERDASH_RDP_TEST_TOOLCHAIN_FINGERPRINT=key-test /bin/bash "$KEY_TEST_REPO/Scripts/ensure-rdp-dependencies.sh" --print-key)"
printf '\n# Informational bootstrap-only change.\n' >> "$KEY_TEST_REPO/Scripts/ensure-rdp-dependencies.sh"
KEY_AFTER="$(env _SERVERDASH_RDP_TEST_TOOLCHAIN_FINGERPRINT=key-test /bin/bash "$KEY_TEST_REPO/Scripts/ensure-rdp-dependencies.sh" --print-key)"
assert_equal "$KEY_BEFORE" "$KEY_AFTER" "bootstrap implementation hash changed the native cache key"

# Version gate: a payload is only valid for the current key when its headers
# and every architecture slice contain the pinned FreeRDP/WinPR and OpenSSL
# releases. Each case starts from a valid entry, forges a stale variant whose
# manifest hashes are self-consistent, and expects verify-only to reject it and
# ensure to rebuild it.
VERSION_CACHE="$TEST_ROOT/version-cache"
VERSION_WORKTREE="$TEST_ROOT/version-worktree"
VERSION_KEY="$(cache_key fixture-version)"
VERSION_ARTIFACT="$VERSION_CACHE/artifacts/$VERSION_KEY"
VERSION_ARCHIVE="$VERSION_ARTIFACT/ServerDashRDP.xcframework/macos-arm64_x86_64/libServerDashRDP.a"
run_ensure "$VERSION_CACHE" "$VERSION_WORKTREE" fixture-version --quiet
run_ensure "$VERSION_CACHE" "$VERSION_WORKTREE" fixture-version --verify-only --quiet

expect_stale_entry_rebuilt() {
    local message="$1"
    local builds_before

    if run_ensure "$VERSION_CACHE" "$VERSION_WORKTREE" fixture-version --verify-only --quiet >/dev/null 2>&1; then
        fail "verify-only accepted $message"
    fi
    builds_before="$(build_count)"
    run_ensure "$VERSION_CACHE" "$VERSION_WORKTREE" fixture-version --quiet
    assert_equal "$((builds_before + 1))" "$(build_count)" "ensure did not rebuild $message"
    run_ensure "$VERSION_CACHE" "$VERSION_WORKTREE" fixture-version --verify-only --quiet
}

# 1. Relabelled: complete old libraries and headers under the new labels.
for stale_arch in arm64 x86_64; do
    sed -i '' -e "s/^$stale_arch:$PINNED_FREERDP_VERSION\$/$stale_arch:$FAKE_OLD_FREERDP_VERSION/" \
        -e "s/^$stale_arch:OpenSSL $PINNED_OPENSSL_VERSION /$stale_arch:OpenSSL $FAKE_OLD_OPENSSL_VERSION /" "$VERSION_ARCHIVE"
done
sed -i '' "s/\"$PINNED_FREERDP_VERSION\"/\"$FAKE_OLD_FREERDP_VERSION\"/" \
    "$VERSION_ARTIFACT/Headers/freerdp3/freerdp/version.h" "$VERSION_ARTIFACT/Headers/winpr3/winpr/version.h"
sed -i '' "s/\"$PINNED_OPENSSL_VERSION\"/\"$FAKE_OLD_OPENSSL_VERSION\"/" "$VERSION_ARTIFACT/Headers/openssl/opensslv.h"
rehash_artifact_manifest "$VERSION_ARTIFACT"
expect_stale_entry_rebuilt "relabelled old FreeRDP/OpenSSL libraries"

# 2. Only the x86_64 slice still carries the old OpenSSL objects.
sed -i '' "s/^x86_64:OpenSSL $PINNED_OPENSSL_VERSION /x86_64:OpenSSL $FAKE_OLD_OPENSSL_VERSION /" "$VERSION_ARCHIVE"
rehash_artifact_manifest "$VERSION_ARTIFACT"
expect_stale_entry_rebuilt "an x86_64 slice with old OpenSSL"

# 3. An arm64 slice with old FreeRDP/WinPR objects.
sed -i '' "s/^arm64:$PINNED_FREERDP_VERSION\$/arm64:$FAKE_OLD_FREERDP_VERSION/" "$VERSION_ARCHIVE"
rehash_artifact_manifest "$VERSION_ARTIFACT"
expect_stale_entry_rebuilt "an arm64 slice with old FreeRDP"

# 4. A slice that mixes the new OpenSSL with additional old OpenSSL objects.
printf 'arm64:OpenSSL %s 1 Jan 2026\n' "$FAKE_OLD_OPENSSL_VERSION" >> "$VERSION_ARCHIVE"
rehash_artifact_manifest "$VERSION_ARTIFACT"
expect_stale_entry_rebuilt "a slice mixing two OpenSSL releases"

# 5. New libraries with headers from the old release.
sed -i '' "s/\"$PINNED_OPENSSL_VERSION\"/\"$FAKE_OLD_OPENSSL_VERSION\"/" "$VERSION_ARTIFACT/Headers/openssl/opensslv.h"
rehash_artifact_manifest "$VERSION_ARTIFACT"
expect_stale_entry_rebuilt "old OpenSSL headers"

sed -i '' "s/\"$PINNED_FREERDP_VERSION\"/\"$FAKE_OLD_FREERDP_VERSION\"/" "$VERSION_ARTIFACT/Headers/winpr3/winpr/version.h"
rehash_artifact_manifest "$VERSION_ARTIFACT"
expect_stale_entry_rebuilt "old WinPR headers"

# 6. Correct payload, but the manifest version label disagrees.
/usr/bin/plutil -replace freerdpVersion -string "$FAKE_OLD_FREERDP_VERSION" "$VERSION_ARTIFACT/build-manifest.json"
/usr/bin/plutil -convert json "$VERSION_ARTIFACT/build-manifest.json"
expect_stale_entry_rebuilt "a manifest that names another FreeRDP release"
assert_artifact_payload_only "$VERSION_ARTIFACT"

# A freshly built payload with stale headers or a stale slice must fail before
# publish and must not replace the valid current entry.
STALE_BUILD_KEY="$(cache_key fixture-stale-build)"
for stale_build in FAKE_STALE_ARCH=x86_64 FAKE_STALE_ARCH=all FAKE_STALE_HEADERS=1; do
    STALE_BUILD_LOG="$TEST_ROOT/stale-build.log"
    if (export "$stale_build"; run_ensure "$CACHE" "$TEST_ROOT/stale-build-worktree" fixture-stale-build --quiet) \
        >"$STALE_BUILD_LOG" 2>&1; then
        fail "stale build ($stale_build) was published"
    fi
    grep -Fq "does not contain FreeRDP/WinPR $PINNED_FREERDP_VERSION and OpenSSL $PINNED_OPENSSL_VERSION" "$STALE_BUILD_LOG" \
        || fail "stale build ($stale_build) did not report the version mismatch"
    assert_missing "$CACHE/artifacts/$STALE_BUILD_KEY" "stale build ($stale_build) published a cache entry"
    if find "$CACHE" -maxdepth 1 -name ".staging.$STALE_BUILD_KEY.*" -print | grep -q .; then
        fail "stale build ($stale_build) left a staging directory"
    fi
done
VERSION_BUILDS_BEFORE="$(build_count)"
FAKE_STALE_ARCH=x86_64 run_ensure "$VERSION_CACHE" "$VERSION_WORKTREE" fixture-version --force-source-build --quiet \
    >/dev/null 2>&1 && fail "forced stale rebuild unexpectedly succeeded"
assert_equal "$((VERSION_BUILDS_BEFORE + 1))" "$(build_count)" "forced stale rebuild did not run the builder"
run_ensure "$VERSION_CACHE" "$VERSION_WORKTREE" fixture-version --verify-only --quiet

# The manifest must pin exactly one well-formed FreeRDP and OpenSSL archive.
for broken_manifest in duplicate-freerdp malformed-openssl missing-openssl; do
    BROKEN_REPO="$TEST_ROOT/broken-manifest-$broken_manifest"
    mkdir -p "$BROKEN_REPO/Scripts" "$BROKEN_REPO/Vendor/RDP"
    cp "$ENSURE" "$BROKEN_REPO/Scripts/ensure-rdp-dependencies.sh"
    cp "$FAKE_BUILDER" "$BROKEN_REPO/Scripts/build-rdp-dependencies.sh"
    case "$broken_manifest" in
        duplicate-freerdp)
            { cat "$ROOT/Vendor/RDP/dependencies.sha256"
              printf '%064d  freerdp-%s.tar.gz\n' 0 "$FAKE_OLD_FREERDP_VERSION"; } \
                > "$BROKEN_REPO/Vendor/RDP/dependencies.sha256"
            ;;
        malformed-openssl)
            sed "s/openssl-$PINNED_OPENSSL_VERSION\\.tar\\.gz/openssl-$PINNED_OPENSSL_VERSION-beta1.tar.gz/" \
                "$ROOT/Vendor/RDP/dependencies.sha256" > "$BROKEN_REPO/Vendor/RDP/dependencies.sha256"
            ;;
        missing-openssl)
            grep -v ' openssl-' "$ROOT/Vendor/RDP/dependencies.sha256" > "$BROKEN_REPO/Vendor/RDP/dependencies.sha256"
            ;;
    esac
    if env _SERVERDASH_RDP_TEST_TOOLCHAIN_FINGERPRINT=broken \
        /bin/bash "$BROKEN_REPO/Scripts/ensure-rdp-dependencies.sh" --print-key >/dev/null 2>&1; then
        fail "ensure accepted a manifest with $broken_manifest"
    fi
done

# The lower-level builder discards per-architecture objects from a different
# manifest or recipe before downloading, and reuses them only for an exact
# recipe match. Downloads fail offline, so no source is built here.
REUSE_BUILD="$TEST_ROOT/reuse-builder"
REUSE_DOWNLOADS="$TEST_ROOT/reuse-downloads"
mkdir -p "$REUSE_BUILD/install-arm64/lib" "$REUSE_BUILD/install-x86_64/lib" \
    "$REUSE_BUILD/openssl-arm64" "$REUSE_BUILD/freerdp-x86_64" "$REUSE_BUILD/universal"
printf 'com.serverdash.app.native-rdp-builder-v1\n' > "$REUSE_BUILD/.serverdash-rdp-builder-v1"
printf 'dependencies=stale\n' > "$REUSE_BUILD/.serverdash-rdp-recipe"
printf 'OpenSSL %s\n' "$FAKE_OLD_OPENSSL_VERSION" > "$REUSE_BUILD/install-arm64/lib/libssl.a"
printf 'OpenSSL %s\n' "$FAKE_OLD_OPENSSL_VERSION" > "$REUSE_BUILD/install-x86_64/lib/libssl.a"
printf 'stale\n' > "$REUSE_BUILD/libServerDashRDP-arm64.a"
printf 'stale\n' > "$REUSE_BUILD/universal/libServerDashRDP.a"
run_offline_builder() {
    env PATH="$FAKE_CURL_DIRECTORY:$PATH" RDP_BUILD_ROOT="$REUSE_BUILD" RDP_DOWNLOAD_CACHE="$REUSE_DOWNLOADS" \
        RDP_OUTPUT_DIR="$REUSE_BUILD" /bin/bash "$BUILDER" >/dev/null 2>&1
}
run_offline_builder && fail "offline builder unexpectedly succeeded"
for stale_path in install-arm64 install-x86_64 openssl-arm64 freerdp-x86_64; do
    assert_missing "$REUSE_BUILD/$stale_path" "builder kept objects from another recipe"
done
# Merged archives are always rewritten by libtool/lipo, so they are not pre-deleted.
assert_exists "$REUSE_BUILD/libServerDashRDP-arm64.a" "builder pre-deleted a merged archive"
grep -Fq "dependencies=$(shasum -a 256 "$ROOT/Vendor/RDP/dependencies.sha256" | awk '{ print $1 }')" \
    "$REUSE_BUILD/.serverdash-rdp-recipe" || fail "builder did not record the current recipe"
mkdir -p "$REUSE_BUILD/install-arm64/lib"
printf 'current\n' > "$REUSE_BUILD/install-arm64/lib/libssl.a"
run_offline_builder && fail "offline builder unexpectedly succeeded"
assert_exists "$REUSE_BUILD/install-arm64/lib/libssl.a" "builder discarded objects from the current recipe"

# Managed builder paths that are links or have an unexpected type are refused
# before any cleanup, stamp write or output write, and every file inside and
# outside the private fixture keeps its content. All fixtures live in TEST_ROOT.
SAFETY_ROOT="$TEST_ROOT/builder-safety"
SAFETY_OUTSIDE="$SAFETY_ROOT/outside"
SAFETY_DOWNLOADS="$SAFETY_ROOT/downloads"

new_safety_root() {
    local root="$SAFETY_ROOT/$1"
    rm -rf "$root" "$SAFETY_OUTSIDE"
    mkdir -p "$root/install-arm64/lib" "$root/universal" "$SAFETY_OUTSIDE/lib" "$SAFETY_OUTSIDE/universal"
    printf 'com.serverdash.app.native-rdp-builder-v1\n' > "$root/.serverdash-rdp-builder-v1"
    printf 'dependencies=stale\n' > "$root/.serverdash-rdp-recipe"
    printf 'stale arm64 openssl\n' > "$root/install-arm64/lib/libssl.a"
    printf 'outside library\n' > "$SAFETY_OUTSIDE/universal/libServerDashRDP.a"
    printf 'outside openssl\n' > "$SAFETY_OUTSIDE/lib/libssl.a"
    printf 'outside stamp\n' > "$SAFETY_OUTSIDE/stamp"
    printf '%s\n' "$root"
}

snapshot_tree() {
    (cd "$1" && find . \( -type f -o -type l -o -type d \) -print | LC_ALL=C sort | while IFS= read -r entry; do
        if [[ -L "$entry" ]]; then
            printf '%s -> %s\n' "$entry" "$(readlink "$entry")"
        elif [[ -f "$entry" ]]; then
            printf '%s %s\n' "$entry" "$(shasum -a 256 "$entry" | awk '{ print $1 }')"
        else
            printf '%s/\n' "$entry"
        fi
    done)
}

run_safety_builder() {
    local root="$1"
    local output="${2:-$1}"
    env PATH="$FAKE_CURL_DIRECTORY:$PATH" RDP_BUILD_ROOT="$root" RDP_DOWNLOAD_CACHE="$SAFETY_DOWNLOADS" \
        RDP_OUTPUT_DIR="$output" /bin/bash "$BUILDER" >"$SAFETY_ROOT/builder.log" 2>&1
}

expect_safety_refusal() {
    local label="$1"
    local root="$2"
    local output="${3:-$2}"
    local before_root
    local before_output
    local before_outside

    before_root="$(snapshot_tree "$root")"
    before_output="$(snapshot_tree "$output")"
    before_outside="$(snapshot_tree "$SAFETY_OUTSIDE")"
    run_safety_builder "$root" "$output" && fail "builder accepted $label"
    grep -Fq 'managed path must' "$SAFETY_ROOT/builder.log" || fail "builder did not report $label: $(cat "$SAFETY_ROOT/builder.log")"
    assert_equal "$before_root" "$(snapshot_tree "$root")" "builder changed its root after refusing $label"
    assert_equal "$before_output" "$(snapshot_tree "$output")" "builder changed its output after refusing $label"
    assert_equal "$before_outside" "$(snapshot_tree "$SAFETY_OUTSIDE")" "builder changed data outside its root for $label"
}

mkdir -p "$SAFETY_ROOT"
root="$(new_safety_root universal-link)"
rm -rf "$root/universal"; ln -s "$SAFETY_OUTSIDE/universal" "$root/universal"
expect_safety_refusal "a linked universal directory" "$root"

root="$(new_safety_root install-link)"
rm -rf "$root/install-arm64"; ln -s "$SAFETY_OUTSIDE" "$root/install-arm64"
expect_safety_refusal "a linked install prefix" "$root"

root="$(new_safety_root build-tree-link)"
ln -s "$SAFETY_OUTSIDE" "$root/freerdp-x86_64"
expect_safety_refusal "a linked FreeRDP build tree" "$root"

root="$(new_safety_root stamp-link)"
rm -f "$root/.serverdash-rdp-recipe"; ln -s "$SAFETY_OUTSIDE/stamp" "$root/.serverdash-rdp-recipe"
expect_safety_refusal "a linked recipe stamp" "$root"

root="$(new_safety_root stamp-directory)"
rm -f "$root/.serverdash-rdp-recipe"; mkdir "$root/.serverdash-rdp-recipe"
expect_safety_refusal "a recipe stamp directory" "$root"

root="$(new_safety_root archive-directory)"
mkdir "$root/libServerDashRDP-arm64.a"
expect_safety_refusal "a merged archive directory" "$root"

root="$(new_safety_root openssl-file)"
printf 'not a directory\n' > "$root/openssl-x86_64"
expect_safety_refusal "an OpenSSL build tree file" "$root"

root="$(new_safety_root merged-archive-link)"
ln -s "$SAFETY_OUTSIDE/universal/libServerDashRDP.a" "$root/universal/libServerDashRDP.a"
expect_safety_refusal "a linked universal archive" "$root"

root="$(new_safety_root separate-output)"
output="$SAFETY_ROOT/separate-output-dir"
rm -rf "$output"; mkdir -p "$output/universal"
printf 'com.serverdash.app.native-rdp-builder-v1\n' > "$output/.serverdash-rdp-builder-v1"
ln -s "$SAFETY_OUTSIDE" "$output/universal/Headers"
expect_safety_refusal "linked output headers" "$root" "$output"
rm -f "$output/universal/Headers"; ln -s "$SAFETY_OUTSIDE" "$output/ServerDashRDP.xcframework"
expect_safety_refusal "a linked output XCFramework" "$root" "$output"

# A recipe stamp that shares an inode with an outside file is replaced by
# rename: the outside file keeps its bytes, the stamp gets the full new recipe,
# and no staging file remains.
root="$(new_safety_root stamp-hardlink)"
rm -f "$root/.serverdash-rdp-recipe"; ln "$SAFETY_OUTSIDE/stamp" "$root/.serverdash-rdp-recipe"
run_safety_builder "$root" && fail "offline builder unexpectedly succeeded"
assert_equal "outside stamp" "$(cat "$SAFETY_OUTSIDE/stamp")" "recipe update wrote through a hard link"
grep -Fq "dependencies=$(shasum -a 256 "$ROOT/Vendor/RDP/dependencies.sha256" | awk '{ print $1 }')" \
    "$root/.serverdash-rdp-recipe" || fail "hard-linked recipe stamp was not replaced"
assert_equal "3" "$(wc -l < "$root/.serverdash-rdp-recipe" | tr -d '[:space:]')" "recipe stamp is incomplete"
if find "$root" -maxdepth 1 -name '.serverdash-rdp-recipe.*' -print | grep -q .; then
    fail "recipe staging file was left behind"
fi
assert_missing "$root/install-arm64" "recipe change kept a stale install prefix"
assert_equal "outside openssl" "$(cat "$SAFETY_OUTSIDE/lib/libssl.a")" "recipe cleanup changed outside data"

# Normal reuse in the same fixture family is unaffected: an exact recipe keeps
# valid per-architecture objects.
mkdir -p "$root/install-arm64/lib"
printf 'current\n' > "$root/install-arm64/lib/libssl.a"
run_safety_builder "$root" && fail "offline builder unexpectedly succeeded"
assert_equal "current" "$(cat "$root/install-arm64/lib/libssl.a")" "exact recipe discarded valid objects"
rm -rf "$SAFETY_ROOT"

printf 'RDP cache tests passed.\n'
