# Compositor for Intel Macs (unofficial x86_64 fork)

This fork adds a working **Intel (x86_64)** build of [Compositor](https://github.com/robbietilton/Compositor).
Upstream Compositor requires macOS 26.0 or later on Apple silicon; this fork keeps the macOS 26 requirement but
builds and runs on Intel Macs, with an in-app update feed for x86_64 releases.

It is an unofficial, community-maintained fork, not affiliated with or supported by upstream. Both are MIT licensed.

## Download and install

Get the latest `Compositor-<version>-x86_64.dmg` from
[GitHub Releases](https://github.com/Xiao4/Compositor-intel/releases/latest). The `.zip` is a fallback.

- Requires **macOS 26.0 or later** on an **Intel Mac** (x86_64 only; it will not run on Apple silicon).
- The build is **ad-hoc signed, sandboxed and not notarized**. On first launch macOS may say the developer cannot be
  verified or that the app is damaged. Right-click (Control-click) `Compositor.app` -> **Open**, or clear the download
  quarantine once:
  ```sh
  xattr -dr com.apple.quarantine "/Applications/Compositor.app"
  ```
- Keep the app in `/Applications`: Sparkle installs updates there.

## Updates

The app updates itself from this fork's own x86_64-only Sparkle feed:

```
https://raw.githubusercontent.com/Xiao4/Compositor-intel/intel-local/intel/appcast.xml
```

Sparkle is enabled in the distributed app (`SUEnableAutomaticChecks = true`). Use **Compositor > Check for Updates…**
or let it check automatically. Updates are downloaded from this fork's GitHub Releases and verified with the fork's
EdDSA public key:

```
hVwZS4R16kr5jnk+8hp9rwQi4QN5Z8wRAVZI6SYaRGk=
```

The private key is kept in the maintainer's login Keychain (account `compositor-intel`) and is never committed.
Earlier Intel builds that removed `SUFeedURL` cannot update themselves; install one release from this fork manually
to switch to the fork feed. After that, in-app updates work for future releases.

## What this fork changes

All Intel changes are in the `intel-local` branch, on top of the upstream release tag:

1. **Architectures** — `Compositor.xcodeproj/project.pbxproj`: the project-level `ARCHS = arm64` in Debug and Release
   becomes `ARCHS = "$(ARCHS_STANDARD)"`, and the build is made with `ARCHS=x86_64`.
2. **Local ad-hoc signing** — new `Config/Compositor-Local.entitlements`: upstream entitlements plus
   `com.apple.security.cs.disable-library-validation`, so an ad-hoc app with hardened runtime can load the embedded
   Sparkle framework. App Sandbox and hardened runtime stay enabled.
3. **Discrete-GPU texture readback** — new `Compositor/Rendering/MetalReadback.swift` (`synchronizeForCPURead`, a no-op
   on unified memory) called from `MetalWarp.read` and `MetalDispersion.run` before `getBytes`. Without it, on
   Intel Macs with discrete AMD GPUs Smudge/Liquify strokes vanish and RGB Split/lens dispersion return unprocessed
   pixels. `CompositorTests/GPUCanvasTests.swift` gets the same synchronization before its comparison readback.
4. **WebP x86 fallback** — `Compositor/ThirdParty/libwebp/src/dsp/cpu.h`: defines `WEBP_NO_X86_SIMD` on x86 because the
   vendored libwebp subset contains only C + NEON code; this avoids missing `*SSE2` symbols and uses the C path.
5. **Fork update channel** — `Config/Info.plist` points `SUFeedURL` at this fork's `intel/appcast.xml` and uses the
   fork's `SUPublicEDKey`, keeping Sparkle enabled for x86_64-only updates.

## Known limitations

- No Neural Engine: DepthMini (Volumetric Light fog) and Vision tools are slower on Intel.
- Canvases above 16,384 px per side or about 16 MP use the CPU path; discrete-GPU copies are slower than unified memory.
- Ad-hoc signed and not notarized: Gatekeeper needs right-click Open / quarantine clear on first install.
- Updates depend on this fork following upstream releases; builds are x86_64 only.

## Build and release

Requires macOS 26 on an Intel Mac with Xcode 26 or later.

```sh
intel/build.sh                                   # x86_64 Release -> build/Build/Products/Release/Compositor.app
intel/prepare-app.sh                             # re-sign a staging copy, keep fork Sparkle config -> intel/staging/
intel/package.sh intel/staging/Compositor.app    # -> intel/dist/Compositor-<version>-x86_64.dmg + .zip + SHA256SUMS.txt
```

To publish a release (maintainers), with the Sparkle EdDSA key in the login Keychain under account
`compositor-intel` and `gh` signed in:

```sh
RELEASE_NOTES=$'First change\nSecond change' intel/publish.sh
```

`publish.sh` signs the final DMG with Sparkle's `sign_update`, creates the GitHub Release `v<version>-intel`, writes
`intel/appcast.xml`, and commits/pushes it to `intel-local`. `sparkle:version` is the app's `CFBundleVersion`; it must
strictly increase for Sparkle to offer an update. To re-release the same upstream version, raise `CURRENT_PROJECT_VERSION`
(for example from `96` to `96.1`) before building.

Generate the signing key once on a maintainer machine (private key stays in the Keychain):

```sh
"build/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys" --account compositor-intel
```
