# XHS_Downloader_iOS — Project Guidelines

## App Identity

- `bundleId`: `io.github.miohalationm.xhsdownloader`
- `shareExtensionBundleId`: `io.github.miohalationm.xhsdownloader.ShareExtension`
- `appGroup`: `group.io.github.miohalationm.xhsdownloader`
- `legacyLocked`: `false` *(already migrated to canonical `io.github.miohalationm.*`)*
- `distribution`: `directGitHub`
- `publicRepo`: `MiohalationM/XHS_Downloader_iOS`
- `urlScheme`: `xhsdn`
- `localization`: `multiLocale` (`en`, `zh-Hans`, `zh-Hant` via `Localizable.xcstrings`)
- `releaseTrack`: `Track B` *(local `ios-sim` Release `arm64` IPA + `gh release create --verify-tag`; cloud `ci.yml` runs lint, unit tests, and unsigned build verification)*

## Build & Test Rules (8 GB M1 Mac)

- All iOS build, test, screenshot, and Release packaging commands MUST run via `~/.local/bin/ios-sim` (`ios-sim build`, `ios-sim test`, `ios-sim shot`, `ios-sim lease --no-boot`). Never open Simulator GUI or run concurrent raw `xcodebuild` commands.
- Keep `MARKETING_VERSION` and monotonic `CURRENT_PROJECT_VERSION` synchronized across all targets and configurations in `XHS_Downloader_iOS.xcodeproj/project.pbxproj` and the badge in `README.md`.
- Never commit personal `DEVELOPMENT_TEAM` values, certificates, provisioning profiles, or `dist/*.ipa` binaries. Keep basename-only `dist/*.ipa.sha256` manifests tracked when publishing Releases.
