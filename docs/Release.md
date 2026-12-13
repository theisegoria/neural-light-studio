# Packaging for macOS

Run the script from a clean checkout on an Apple silicon Mac with Xcode 27. Complete the package tests and the graphical smoke check before distribution. The script builds the Release application and the matching command-line tool in a temporary directory. Outputs default to `dist/`. Use `--output DIR` to select another directory.

| Command | Result |
|---|---|
| `./script/release.sh --check` | Check the project, sample and required notices without building or signing. |
| `./script/release.sh --local` | Create an ad hoc disk image for local testing. |
| `./script/release.sh --signed --identity "$DEVELOPER_ID_APPLICATION"` | Create a timestamped Developer ID build without submitting it to Apple. |
| `./script/release.sh --notarize --identity "$DEVELOPER_ID_APPLICATION" --notary-profile "$NOTARY_PROFILE"` | Send the signed app archive and signed disk image to Apple, wait for acceptance, then staple and validate both tickets. |

The last two modes require an installed Developer ID Application identity. The final mode also needs a previously configured notarytool keychain profile. Pass only the profile name. Keep credentials outside the repository. The script never publishes a release.

Each image contains the app, an Applications shortcut, an identical standalone copy of its embedded CLI, examples, portable runtime sources, documentation and license notices. The script checks the app and CLI signatures and runs the CLI against the bundled sample. It verifies the disk image and writes a SHA-256 file alongside it. Local builds and signed-only builds have explicit filename suffixes. The script refuses to replace existing output.

Before publishing a notarized image, mount it on a separate Mac, drag the app into Applications, open the sample and verify a runtime export. Copy the sample to a writable location to test document saves. Test the command-line tool separately. The [Apple distribution guide](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution) and [notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow) describe the platform checks.

## Alternate Xcode account workflow

If Xcode already has a signed-in account, the alternate `./script/release-xcode.sh` archives the checked-in application scheme with the same embedded CLI used during development. Signing overrides apply to the archive command only. The embedded tool lives at `Contents/MacOS/` inside the app.

Run `./script/release-xcode.sh --local` for a local ad hoc test, with no provisioning or Apple submissions. For the two distribution modes, set `DEVELOPMENT_TEAM` to the existing account's team ID outside the repository. Both distribution modes let Xcode manage signing and provisioning.

- `./script/release-xcode.sh --signed` exports a Developer ID build without submitting it for notarization.
- `./script/release-xcode.sh --notarize` submits the archive once using Xcode and retrieves the stapled app. The nested CLI is included in that submission. The disk image is an unsigned transport container. To sign and notarize the image itself, use the profile-based workflow above.
- `./script/release-xcode.sh --resume RUN_DIRECTORY` retries fetching the existing submission. It does not upload another archive.

The script retains the local Xcode archive and dSYMs in a separate run directory. Keep that directory private. Only the final disk image and matching checksum are candidates for distribution.


## Public files

Both workflows use [the release file list](../script/release-files.txt) for examples, documentation and portable runtime sources. Add a path only after reviewing its contents. The package check rejects missing, empty or linked inputs. Extra files in `Examples` or `docs` stay out of the package. An unexpected entry in `Runtime` stops the build because Xcode embeds that directory. The scripts compare the embedded files with the published runtime before distribution.

The installed CLI can [measure and report results](Benchmarks.md) from a writable folder. Outside a matching checkout it records an unknown revision and excludes that run from clean baselines. To build a baseline, run the matching release binary from the clean root of its source revision.

Keep the standalone `Command Line` directory alongside `Runtime` for GPU benchmarks and decoder export. The command inside the app can use its bundled copy.

Run `./script/test_release_inputs.sh` to check the staged files, permissions and failure cases in a temporary checkout without signing.
