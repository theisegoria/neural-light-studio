# Receive a Light Reference capture

Both devices need the same local network. Keep the phone unlocked during delivery. The link sends one saved capture at a time, with no cloud relay. To use AirDrop or Files instead, choose **Share** on the phone and **File → Import Capture…** on the Mac.

**Share** prepares a temporary copy of the selected capture before opening the system share sheet. It checks the manifest and each listed file, including the original brackets. Unlisted files stay in the library. Allow space for one extra copy and keep the phone unlocked. You can cancel preparation without changing the saved capture.

If Files replaces the selected manifest or a listed file fails its size or hash check, sharing stops. Return to Library and select the updated capture. The Mac checks the copied manifest against the exact version selected for import before adding it to the project.

1. In Neural Light Studio, choose **File → Pair iPhone…** and keep the window open. Only this window starts a listener. **Stop Listening** or closing the window stops new connections.
2. In Light Reference, choose **Library → Macs → Scan Pairing Code**. Allow camera and local network access. The iPhone stores the certificate pin in its Keychain. The QR code expires after five minutes and works once. Scanning alone sends no capture.
3. Choose **Send to Mac** beside a saved capture in Library. Check the paired Mac, then tap **Send to Mac** on the transfer screen.
4. On the Mac, review the capture ID, file count and size. Approve within two minutes. Declining consumes the code. A new capture needs a fresh code.
5. Select the target project, save it and enable project history. Choose **File → Import Received Capture…** and pick the package to add a pinned reference.

The Mac saves approved files under `~/Library/Application Support/Neural Light Studio/Captures/`. Delivery and project import are separate. Importing copies the package into the project’s `captures/` folder and pins the manifest in its history. The original stays in the inbox. Use **Show Latest in Finder** to find it. An existing capture ID cannot be overwritten. To receive a revised copy with the same ID, move the previous inbox copy elsewhere first.

To revoke a pin, choose **Settings → Macs → Forget Mac** on the iPhone. **Reset Pairing…** on the Mac discards its local certificate and requires a new pairing. Keep the QR code private.

## Compatibility checks

The [CompanionLink 1.0 transport](../Sources/CompanionLink/LinkProtocol.swift) is pinned to the six source files and one test file from Face Animation Studio. Bonjour advertises `_studiocompanion._tcp` with the studio ID `neural-light`. This studio accepts only `io.github.theisegoria.lightreference`. The transfer includes `manifest.json` and its listed files, up to 256 files and 1 GiB in total. Unlisted files stay on the phone. Successful transport confirms file hashes. Studio validation checks the manifest and capture content again before use.

Run `./script/check_companion_link.sh` on macOS to verify all pinned hashes and exercise the local TLS transfer tests. The application-specific replay builds a synthetic HDR capture, sends it to a local listener with Bonjour disabled, checks the received files and imports the package into a test project. It also checks invalid pairing codes, damaged payloads and invalid sizes. The tests use temporary identities and in-memory secrets. They cannot validate the camera, real Wi-Fi discovery, Keychain access in a signed app or phone hardware. These remain in the [device checklist](../iOS/docs/DEVICE_CHECKS.md).
