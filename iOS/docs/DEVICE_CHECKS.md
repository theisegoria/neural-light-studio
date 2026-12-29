# Light Reference device checks

These checks need an iPhone and a real room. No automated test covers them. Every row starts Unverified. Only the person who ran the check on a phone changes a row, and writes the phone, the iOS version and the date beside it.

Build the app from `iOS/project.yml` with XcodeGen, set a development team in Xcode for the device build, and run it on the phone. The project file ships with no team and with code signing off.

Record for each run: iPhone model, iOS version, RAW format the Setup screen reports, bracket count, and exposure step.

## P0-3 Bracket capture

| # | Check | How | Result |
| --- | --- | --- | --- |
| 1 | The app asks for camera access once and explains why. | First launch on a clean install. | Unverified |
| 2 | Setup reports RAW brackets and the phone's real bracket limit. | Read "This iPhone" and the bracket picker. | Unverified |
| 3 | A tap locks focus, exposure and white balance, and they stay locked. | Tap the preview, then point at a brighter area. The preview must not re-expose. | Unverified |
| 4 | The level reads 0° when the phone is level, in portrait and in landscape. | Compare with a spirit level. | Unverified |
| 5 | "Tripod steady" shows on a tripod and clears when the phone is held. | Mount, wait a second, then lift the phone. | Unverified |
| 6 | The clipped overlay marks the lamp and not the walls. | Point at a lit lamp. | Unverified |
| 7 | A five-bracket shot of a lamp-lit room shows no motion between brackets. | Open the five DNG files from the Files app and flip between them. Write the phone, the RAW format and the bracket count here. | Unverified |
| 8 | The merged image keeps detail in the lampshade and in the shadowed corner. | Review, move the exposure slider across its range. | Unverified |
| 9 | Recorded exposure times and ISO match the DNG metadata. | Compare `camera.json` with each DNG. | Unverified |
| 10 | The decoded RAW is linear: doubling the exposure time doubles unclipped values. | Compare two brackets of a grey card in `bracket` values from the merge. | Unverified |
| 11 | Lens stabilization is off for the bracket. | `camera.json` says `off` and the brackets align. | Unverified |
| 12 | A phone without Bayer RAW still shoots, and the capture says it is not linear. | Run on such a phone, or note that none was available. | Unverified |
| 13 | Each shot records a camera pose after Room has been opened once. | Review shows a position. `poseSource` is `ARFrame.camera.transform`. | Unverified |
| 14 | The pose is right to a few centimetres. | Measure the tripod position from two walls and compare. | Unverified |
| 15 | Without tracking, the shot is kept and says the pose was not recorded. | Shoot before opening Room. | Unverified |
| 16 | The camera preview returns after the pose is read. | Shoot twice in a row. | Unverified |

## P1-1 Room scan and lamps

| # | Check | How | Result |
| --- | --- | --- | --- |
| 17 | Room shows the mesh growing as the phone moves. | LiDAR phone, walk the room. | Unverified |
| 18 | Walls, floor, ceiling and table are classified sensibly. | Read the surface list after "Use this scan". | Unverified |
| 19 | The plan view matches the room's outline and size. | Compare one wall length with a tape measure. | Unverified |
| 20 | A tap places a lamp where the lamp is. | Tap each lamp in the camera view and check the plan. | Unverified |
| 21 | A phone without LiDAR says so and still shoots. | Run on such a phone, or note that none was available. | Unverified |
| 22 | The grey card sets a believable wall colour. | Sample the card, then a wall, and compare with the wall's known paint. | Unverified |
| 23 | `neural-light import room.gltf` and `neural-light lights` accept the real scan. | Run both on the Mac on the shared capture. | Unverified |
| 24 | One real room, end to end: scan, place two lamps, shoot with each lamp alone and with both, train, and run `compare-photo`. | Write the fitted scales, the median error and what looks wrong in a short note. This is the perceptual review. | Unverified |

## Storage, privacy and sharing

| # | Check | How | Result |
| --- | --- | --- | --- |
| 25 | Captures are unreadable while the phone is locked. | Lock the phone and try to read the folder from a paired Mac. | Unverified |
| 26 | The app makes no network connection. | Watch it with a network monitor through one full capture. | Unverified |
| 27 | No capture file holds a location. | Inspect the DNG metadata and `manifest.json`. | Unverified |
| 28 | Share sends the manifest and listed files only, and the Mac's File > Import Capture… accepts them. | Put scratch files in a disposable capture and a shot folder. AirDrop it, verify both scratch files stayed on the phone, then import. Repeat with Save to Files. | Unverified |
| 28a | Cancelling a share preserves the library and releases the temporary copy. | Cancel during preparation, then at the system sheet. Retry, finish the transfer and check temporary storage in the device container. | Unverified |
| 28b | Extra files and replaced payloads block deletion. | Place a note beside a RAW shot in one of two saved packages. Try Delete All, then check that both captures and the note survive. Move the note out, edit one image in place, and confirm the phone refuses that deletion too. | Unverified |
| 29 | A capture near the 1 GiB limit is refused with a clear message, not truncated. | Shoot five-bracket shots until the limit. | Unverified |
| 30 | Delete All removes every capture and the storage figure returns to zero. | Settings. | Unverified |
| 31 | Memory stays within the phone's limit through ten five-bracket shots. | Watch the memory gauge in Xcode. | Unverified |

## Mac app

The Mac app was built but not run when this list was written.

| # | Check | How | Result |
| --- | --- | --- | --- |
| 32 | File > Import Capture… copies a capture to `captures/` beside a saved project with history and lists it under references. | Import the sample capture. | Unverified |
| 33 | The menu item explains what to do for an unsaved project and for a project without history. | Try both. | Unverified |
| 34 | A damaged capture is refused and nothing is copied. | Change one byte of a file in a copy of the sample. | Unverified |

## Local transfer

| # | Check | How | Result |
| --- | --- | --- | --- |
| 35 | Scan Pairing Code shows the right Mac and asks for local network access. | Open File → Pair iPhone in Neural Light Studio, then Library → Macs → Scan Pairing Code on the same Wi-Fi. | Unverified |
| 36 | Exactly one approved capture arrives. | Choose Send to Mac. Match its identifier and size on the Mac, accept once, then open File → Import Received Capture and import into a saved project with history. | Unverified |
| 37 | Decline, timeout or disconnect makes no new capture available. | Try each with a fresh code and a new capture. Check the inbox in Finder. | Unverified |
| 38 | Forget Mac removes the remembered Mac and disables delivery. | Forget it in Settings → Macs, then reopen the app. Pair again to send. | Unverified |
| 39 | An expired code or code for a different studio is refused. | Scan a code after five minutes, then one from another studio. | Unverified |
| 40 | Denied permissions leave Share usable. | Deny camera access or local network access, then share an existing capture with Files. | Unverified |

## Unfinished captures

| # | Check | How | Result |
| --- | --- | --- | --- |
| 41 | A capture survives the end of the app. | Shoot twice, scan the room, end the app in the app switcher and open it again. Choose Continue, shoot once more and save. | Unverified |
| 42 | Save to Library and Delete do what they say. | Repeat check 41 once with each. Restart after it: nothing may be offered. | Unverified |
| 43 | Ending the app during a shot keeps the earlier shots. | End the app while a five-bracket shot is being merged. | Unverified |
