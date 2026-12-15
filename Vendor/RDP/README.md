# Pinned native RDP dependencies

macOS only. The application links a local static universal XCFramework; it never
launches an external RDP client or passes passwords through command-line arguments.

## Provenance

- FreeRDP and WinPR **3.34.2**, tag `3.34.2`, source commit
  `f7bb5b712d625c4213db35ec2b3d2688cf971ff7`. Official release archive:
  https://pub.freerdp.com/releases/freerdp-3.34.2.tar.gz
- OpenSSL **3.5.10** (3.5 LTS), tag `openssl-3.5.10`, source commit
  `938b2b47eb2a7c2d12fd0f23aa14b560249883ca`. Official release archive:
  https://github.com/openssl/openssl/releases/download/openssl-3.5.10/openssl-3.5.10.tar.gz
- Build tool CMake **3.31.12**, official universal macOS archive. CMake is not
  distributed inside the app. Xcode and the macOS SDK are supplied by the builder.

`dependencies.sha256` contains the pinned official archive SHA-256 values.
For the current pins, GitHub tag metadata, release-asset digests and upstream
`.sha256` files were checked on 2026-12-15. The FreeRDP archive is byte-identical
on pub.freerdp.com and GitHub, and the OpenSSL archive matches the
openssl-library.org source listing. Archive hashes are checked on every
dependency build, and the built headers and every architecture slice must report
the pinned FreeRDP/WinPR and OpenSSL releases. The FreeRDP tag signature is
verified by GitHub; the OpenSSL GitHub tag reports an unknown signing key.
We do not claim independent PGP verification. Downloads use HTTPS and pinned hashes.

## Security decision

The originally proposed 3.30.0 is **not used**. With the user's approval, the
baseline was updated to the [3.31.0 security release](https://github.com/FreeRDP/FreeRDP/releases/tag/3.31.0),
including fixes for [negotiation heap overflow](https://github.com/FreeRDP/FreeRDP/security/advisories/GHSA-r9pv-ffph-6gg6),
[NSCodec invalid data](https://github.com/FreeRDP/FreeRDP/security/advisories/GHSA-ffjr-p229-hpch)
and [AVC444 processing](https://github.com/FreeRDP/FreeRDP/security/advisories/GHSA-m85m-3qxv-63h5).
On 2026-12-15 the pins moved from FreeRDP/WinPR 3.31.0 and OpenSSL 3.5.8 to
FreeRDP/WinPR [3.34.2](https://github.com/FreeRDP/FreeRDP/releases/tag/3.34.2)
and OpenSSL [3.5.10](https://github.com/openssl/openssl/releases/tag/openssl-3.5.10),
staying on the OpenSSL 3.5 LTS line. Published FreeRDP advisories for 3.31.0
include [GDI OpaqueRect bounds overflow](https://github.com/FreeRDP/FreeRDP/security/advisories/GHSA-2hm9-2h5q-x525)
(fixed in 3.33.0) and [PatBlt/PolygonCB brush-cache NULL dereference](https://github.com/FreeRDP/FreeRDP/security/advisories/GHSA-v57c-65hw-v6vr)
(fixed in 3.34.0). Every other published FreeRDP advisory that gives a patched
version names 3.34.0 or earlier. Two published advisories name no patched
version:

- [GHSA-rqgv-grx4-xm6x](https://github.com/FreeRDP/FreeRDP/security/advisories/GHSA-rqgv-grx4-xm6x)
  concerns FreeRDP acting as a server or proxy that accepts RDSTLS
  authentication. ServerDash does not enable a server role: it uses FreeRDP
  only as a client and is built with `WITH_SERVER=OFF`. The static library
  still contains shared core code, including server-side symbols.
- [GHSA-rq8f-9xjh-pr3m](https://github.com/FreeRDP/FreeRDP/security/advisories/GHSA-rq8f-9xjh-pr3m)
  lists both its affected and patched versions as N/A. It concerns parsing
  `.rdp` connection files. The ServerDash bridge builds its settings directly
  and does not call FreeRDP's `.rdp` file parser.

Every entry on the
[OpenSSL 3.5 vulnerability list](https://openssl-library.org/news/vulnerabilities-3.5/)
on that date is fixed in 3.5.10 or earlier. Both are upstream version ranges;
ServerDash performed no attack testing.

This is a dated review, not a promise of freedom from unknown vulnerabilities.
Recheck upstream advisories before distributing an RDP-enabled release.

There are no downstream edits to the downloaded FreeRDP/WinPR/OpenSSL sources.
ServerDash's Objective-C bridge, restricted drive service and clipboard service
are in `Native/` and `Sources/RDP*.swift`; they replace the upstream Mac client,
not the RDP protocol library. TLS 1.2+ and NLA are required. Debug logging,
automatic certificate acceptance, old RDP/TLS-only login, gateways and redirection
to a different target are disabled. Only a cryptographically valid self-signed
certificate may be accepted manually, after date checks and fingerprint review.

## Reproducible build procedure

From the repository root:

```sh
./Scripts/macos-dev.sh bootstrap
./Scripts/ensure-rdp-dependencies.sh --verify-only
```

`ensure-rdp-dependencies.sh` computes a content key from the dependency manifest,
build recipe, deployment target, architectures, Xcode, Swift and macOS SDK. It
stores only a validated XCFramework, required headers and a build manifest under
`~/Library/Caches/com.serverdash.app/Native/RDP` (or
`SERVERDASH_RDP_CACHE_DIR`). Each `artifacts/<content-key>/` directory contains
exactly those three immutable payload entries. Verified source archives live in
manifest-addressed sets under `downloads/`, per-key and per-download-set locks
in `locks/`, monotonic last-use sidecars in `usage/`, and active worktree leases
in `leases/`; metadata never changes the validated artifact payload. The cache
root has an ownership marker and refuses unsafe or unrelated non-empty override
directories before any cleanup. Each worktree receives ignored links at
`.build/rdp`; removing that directory or moving the worktree is repaired on the
next ensure.

Concurrent worktrees use a per-key `lockf` lock. Downloads and builds publish
atomically only after hash, header, metadata and exact `arm64`/`x86_64` checks.
A current entry is also rejected and rebuilt unless its `version.h`/`opensslv.h`
headers, its manifest and each architecture slice of the static archive report
the FreeRDP/WinPR and OpenSSL releases named in `dependencies.sha256`; a renamed
label, a stale slice or a second OpenSSL release banner cannot pass.
Failed staging data is removed without poisoning the cache. After a successful
ensure, the current payload and the most recently used previous payload remain;
additional payloads remain only while a live worktree link leases them.
Use `--force-source-build` for an isolated source rebuild. The lower-level
`build-rdp-dependencies.sh` is an implementation tool for the cache producer,
not the normal developer entry point.

The shared `ServerDash` Xcode scheme runs the ensure step before dependency graph
resolution. Direct `xcodebuild -target ServerDash` builds bypass that scheme
action and are unsupported. This remains a pinned source/build recipe, not a
claim of byte-identical output across Xcode versions.

Important build choices: static libraries, LTO disabled, client common/channels
enabled, standalone clients/servers disabled, Mac Audio enabled. Optional
Homebrew JSON/FFmpeg/H.264/JPEG/Opus/URI/Kerberos/CUPS/PCSC/FUSE integrations,
microphone/printer/smart-card/USB/video channels and native protocol debug output
are disabled. JSON is explicitly disabled to avoid ambient Homebrew linkage.
Three options that 3.31.0 did not have are set OFF explicitly.
`WITH_APPLE_VIDEOTOOLBOX` (VideoToolbox H.264 decoding) and
`WITH_CLIPRDR_FILE_APPLE` (client-common pasteboard file transfer) default to ON
on macOS. `WITH_RDPEUDP` (experimental UDP multitransport) already defaults to
OFF. With these settings, the enabled option and channel set matches the 3.31.0
build.
Runtime uses Apple's frameworks plus statically linked OpenSSL/FreeRDP/WinPR;
Homebrew is not a runtime dependency.

## Licenses

FreeRDP/WinPR and OpenSSL use Apache-2.0; full license texts are preserved here.
The WinPR bundled CPU-feature implementation's notice is also retained. These
files are copied into the macOS app's resources. Original source archives retain
all per-file copyright and license notices. The app's own adapter code does not
change upstream licensing.
