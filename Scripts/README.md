# Vendoring pipeline

Scripts in this directory produce the baseline component set that ships inside
`MediaStackServer.app`. Everything is built for macOS 14+ on Apple Silicon and
must run without Homebrew, Docker, Python, Node.js or .NET on the user's Mac.

## Quick start

```sh
Scripts/vendor-all.sh        # stage everything, refresh components.lock.json
Scripts/verify-vendor.sh     # structural checks + archive checksums
```

Individual stages:

| Script | Result |
|---|---|
| `fetch-dotnet-components.sh [id ...]` | Jellyfin, Sonarr, Radarr, Prowlarr in `Vendor/components/<id>/<version>/` |
| `fetch-ffmpeg.sh` | `Vendor/tools/ffmpeg/<version>/bin/{ffmpeg,ffprobe}` |
| `fetch-python-runtime.sh [3.12\|3.14\|all]` | `Vendor/runtimes/python-<version>/` |
| `fetch-node-runtime.sh` | `Vendor/runtimes/node-22.23.5/` |
| `build-bazarr.sh` | Bazarr source + wheels in `Vendor/components/bazarr/<version>/` |
| `build-seerr.sh` | Seerr production tree in `Vendor/components/seerr/<version>/` |
| `build-solver.sh` | Byparr + Playwright Chromium in `Vendor/components/solver/<version>/` |
| `build-transmission.sh` | `transmission-daemon` with static OpenSSL/libevent/curl |
| `generate-notice.sh` | `Resources/NOTICE` from the manifest |
| `lib/update-lock.py` | internal helper for `Resources/components.lock.json` |

## Layout

```
Vendor/
  downloads/                     archive cache, safe to delete
  components/<id>/<version>/     server payloads (what goes into the bundle)
  runtimes/python-<version>/     shared CPython (Bazarr, solver)
  runtimes/node-<version>/       shared Node.js (Seerr)
  tools/ffmpeg/<version>/        shared ffmpeg/ffprobe
  build/                         build trees for source-built components
  .tmp/                          extraction scratch space
```

`Vendor/` is git-ignored. The only committed output is
`Resources/components.lock.json`: version, relative directory, executable and
pinned `artifacts[]` (`url`, `sha256`, `kind`). The app validates this manifest
at startup, and release packaging copies the directories into
`Contents/Resources/Components`.

## Environment

| Variable | Effect |
|---|---|
| `MS_VENDOR_DIR` | staging root, default `<repo>/Vendor` |
| `MS_DOWNLOADS_DIR` | archive cache, default `$MS_VENDOR_DIR/downloads` |
| `MS_FORCE=1` | re-extract even when the target directory already exists |
| `MS_SKIP_SMOKE=1` | skip executable smoke tests |
| `MS_SKIP_SIGN=1` | do not ad-hoc sign staged Mach-O files |

## What the scripts guarantee

- **arm64-only**: `lipo -archs` must return exactly `arm64`; fat binaries are
  rejected.
- **Portable**: `otool -L` and `LC_RPATH` must not reference `/opt/homebrew`,
  `/usr/local/opt`, `/usr/local/Cellar` or `/opt/local`.
- **Runnable**: every component is started with a minimal environment
  (`env -i`, writable `HOME`/`TMPDIR`) before it is accepted.
  - Jellyfin: `--version` (it prints to stderr and exits 1).
  - Sonarr/Radarr/Prowlarr: boot with a private `--data` directory, wait for
    `GET /ping` → 200, then assert the version in the startup log.
  - Bazarr: boot with a private config directory, wait for `GET /` → 200.
  - Seerr: boot with a private config directory, wait for
    `GET /api/v1/status` → 200.
  - Solver: boot, wait for `GET /docs` → 200; `POST /v1` is exercised
    separately against a live page.
  - Transmission: `--version`, then boot with a private config/download
    directory and wait for `GET /transmission/web/` → 200.
  - ffmpeg/ffprobe: `-version`.
- **Signed**: Apple Silicon refuses to execute unsigned Mach-O code, and some
  upstream tarballs are unsigned. Unsigned files are ad-hoc signed
  (`codesign --sign -`). Release packaging replaces this with the Developer ID
  signature and hardened runtime.

## Checksums

Upstreams with published checksums are verified against the pin
(`nodejs.org/SHASUMS256.txt`, OpenSSL's `.sha256`, curl's `.asc`/release notes
where available). Jellyfin, libevent and the Transmission source/DMG do not
publish a machine-readable checksum, so the first download is pinned
trust-on-first-use: the computed sha256 is written to the lock file and every
later run must match it. A changed upstream hash requires an explicit version
bump (or `--force` on `update-lock.py` after manual verification); scripts do
not silently accept new content.

## Source-built components

- **Bazarr** ships the upstream source archive plus a pure-wheel install
  (`pip --target`), so no compiler or system Python is needed at runtime.
- **Seerr** is built with the vendored Node.js 22 and a pinned pnpm, then
  pruned to production dependencies. `CONFIG_DIRECTORY` keeps its state outside
  the bundle. Seerr 3.5.2 pins Next.js 16.4.2, which is affected by moderate
  advisories fixed in 16.4.6; the build upgrades `next` to that patch release
  before installing from the lockfile.
- **Solver** runs Byparr on CPython 3.14. Byparr's stock browser factory targets
  invisible_playwright, which has no darwin engine, so the build applies a small
  patch (`lib/patch-byparr.py`) that swaps it for Playwright Chromium; the
  Chromium build is downloaded into the component and signed ad-hoc.
- **Transmission** is compiled from source against static OpenSSL, libevent and
  curl into a private prefix. The GUI is disabled; only `transmission-daemon`
  and the web client are kept. The web client comes from the official
  notarized `Transmission.app` bundle because the source tarball does not ship
  the generated assets.

## Adding or bumping a component

1. Update the version/URL constants in the relevant `fetch-*.sh` or
   `build-*.sh` script.
2. Run the script. A changed sha256 for an already pinned URL is a hard error —
   confirm the upstream release, then update the pin deliberately.
3. Run `Scripts/generate-notice.sh` and `Scripts/verify-vendor.sh`.
4. Run the package tests: `cd Packages/MediaStackKit && swift test`.

## Release

```sh
Scripts/release.sh
```

One run regenerates `NOTICE`, verifies the vendor tree, builds the arm64 app,
stages every component/runtime/tool, verifies the bundle, signs nested code,
notarizes the app, builds a drag-to-Applications DMG, notarizes the DMG and
writes `build/release/acceptance.md`.

Useful switches for local smoke runs:

| Variable | Effect |
|---|---|
| `MS_SKIP_VENDOR_VERIFY=1` | skip the archive/vendor audit |
| `MS_SKIP_SIGN=1` | leave the app and DMG unsigned |
| `MS_SKIP_NOTARIZE=1` | skip notary submission and Gatekeeper checks |
| `MS_SKIP_DMG=1` | stop after the signed `.app` |
| `MS_CLEAN=1` | remove DerivedData before building |
| `MS_SIGN_IDENTITY="Developer ID Application: ..."` | explicit signing identity |
| `MS_SIGN_ADHOC=1` | ad-hoc signature when no Developer ID exists |
| `MS_NOTARY_PROFILE=...` | `notarytool` keychain profile |
| `MS_APPCAST_URL=...` | Sparkle appcast baked into `Info.plist` |
| `MS_UPDATE_PUBLIC_KEY=...` | Sparkle EdDSA public key baked into `Info.plist` |
| `MS_COMPONENTS_FEED_URL=...` | signed component update manifest URL |

Signing and notarization need a Developer ID Application certificate. The
release script stops with a clear error when none is available; `MS_SIGN_ADHOC=1`
is only meant for local verification of the signing order.

Verification without a Developer ID:

```sh
MS_SIGN_ADHOC=1 MS_SIGN_TIMESTAMP=none Scripts/sign.sh build/release/MediaStackServer.app
Scripts/verify-bundle.sh build/release/MediaStackServer.app
```

`verify-bundle.sh` checks every Mach-O slice, Homebrew paths, symlink integrity
and the `codesign --verify --deep --strict` seal. It tolerates universal
third-party libraries as long as they contain an arm64 slice; the main
executable and every apphost must be arm64-only.

## Application updates

The app embeds Sparkle 2 and reads `SUFeedURL`/`SUPublicEDKey` from `Info.plist`.
Pass `MS_APPCAST_URL` and `MS_UPDATE_PUBLIC_KEY` to `Scripts/release.sh` for a
real release. The Sparkle private key stays in the login keychain; use
Sparkle's `generate_keys`/`sign_update` tools to create it and to sign the DMG
referenced by the appcast. Component updates use the separate signed JSON
manifest (`MS_COMPONENTS_FEED_URL`) and never touch the app bundle.
