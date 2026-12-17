<img src="Resources/IconArtwork/Previews/Default-128.png" width="112" alt="">

# Neural Light Studio

Bake diffuse interreflection in a static scene and compare neural fields with light probes.

**Developer preview** · macOS 27 on Apple silicon · Swift 6 · Apache-2.0

## Try the sample

Open `NeuralLightStudio.xcodeproj` with Xcode 27 and run the app, or use `./script/build_and_run.sh`. Open [Sample.nlightproject](Examples/Sample.nlightproject) from the File menu. The sample uses generated data and runs locally.

Compare the reference and neural views near the box and inspect the error distribution.

Select **CPU** under **Reference tracer** in Sample or Compare to check the lighting independently. The [CPU and hinged-door study](docs/CPUReference.md) includes commands, measurements and current limitations.

Choose **Door** (⌘6) to train the procedural room, scrub the opening angle and compare output blending with single-decode latent blending. **Export Door** saves the closed NLGT, a sparse [runtime patch](docs/NLIGHT_FORMAT.md#nlp1-hinged-door-sidecar), both decoders and a measured quality report. See the [CLI example and limits](docs/CPUReference.md#export-a-hinged-door).

Drag to orbit, use the zoom slider to inspect details, and double-click to reset the camera. Save the project to preserve the inputs. Export creates a separate runtime artifact.

## Check two lamps against known scales

Open [Room.nlightproject](Examples/LampCalibration/Room.nlightproject). In **Compare → Compare Reference Photo…**, click **Choose Capture…** and select [Room.lightreference](Examples/LampCalibration/Room.lightreference). Leave **Direct light** on, use **64 px** or wider and click **Compare**. Shot 01 lights both lamps. Choose 02 or 03 to switch one off. The inspector shows the known scale beside each fitted value and highlights the largest error.

```sh
room=Examples/LampCalibration
neural-light compare-photo "$room/Room.nlightproject" "$room/Room.lightreference" --shot 01
```

The [three-shot synthetic check](docs/Engine.md#recover-known-lamp-scales) recovered the injected gains within 0.04% in the sample room. This checks the fitter with a known renderer. Camera accuracy and real-room appearance still need an iPhone trial.

## Pair Light Reference with this Mac

The [Light Reference](iOS) companion captures bracketed room photos, lamp placements and camera poses. Open **File → Pair iPhone…** in Neural Light Studio. Choose **Library → Macs → Scan Pairing Code** on the phone, then **Send to Mac** for one capture. After approval, return to a saved project with history and choose **File → Import Received Capture…**. AirDrop and Files still work through **File → Import Capture…**. See [local transfer](docs/PhoneLink.md) and [photo comparison](docs/Engine.md#photo-comparison-exploratory).

Open **Compare → Compare Reference Photo…** to inspect a shot, see the fitted layer scales and error map, and save the same four files as `neural-light compare-photo`. See the [inspector guide](docs/Engine.md#compare-in-the-mac-app).

## Compare at equal file size

In Compare, choose **Show leak set** to mark held-out receivers with blocked interpolation paths. **Profile GPU** measures the field and three SH decoders, and **Export comparison** saves the actual four equal-size files, decoder sources and per-sample visibility data. See the [comparison guide](docs/Engine.md#equal-size-comparison) for the CLI and room measurements.

## Independent lighting layers

The [curve example](docs/Curves.md) previews a failing light and a gradual restoration. Use **Compare → Load Curves** and choose [Failure.nlightcurves](Examples/Failure.nlightcurves). The app and command line can bake up to 32 independently weighted layers. Projects and exports with more than eight layers require the [v2 reader](docs/NLIGHT_FORMAT.md). To bake your own rig, [import point, spot and directional lights](docs/Lights.md) from glTF, name the layers, split a layer that holds several lights and merge layers that should share a gain.

## Doors and shutters

For a door swinging while a shutter moves, enable **Fit lighting corrections → Fit overlapping poses together**. The [joint fit](docs/GeometryStates.md#fit-overlapping-poses-together) spends more time tracing the room and keeps the same runtime file format. It lowered average error on all four example rooms, with individual regressions. Inspect the poses you expect to ship.

Open [Shutters.nlightproject](Examples/Shutters.nlightproject) and choose **Scene → Geometry states → Bake variants**. Swing the door and lift the shutter independently. Export one field with a shared decoder, then use the [C99 example](Examples/state_decode.c) to sample it. The [guide](docs/GeometryStates.md) covers node assignment, runtime weights, measured error and memory use. These models need the v3 reader.

Move the sliders and choose **[Inspect pose…](docs/GeometryStates.md#inspect-a-pose)**. Select a receiver to locate it on the error map, isolate blocked paths or show only the samples that got worse. **Check Metal** compares the portable decoders on those same positions. The `state-compare` command can inspect additional poses from a saved bake without retraining.

For several moving groups, try **Fit lighting corrections** before baking. This optional training pass keeps the original field and adds a small companion. On the shipped scene it lowered Open + Raised relative MSE from 0.01366 to 0.00540, although 144 of 448 individual receivers got worse. See [the comparison and host commands](docs/GeometryStates.md#correct-overlapping-states-and-intermediate-poses).

For three groups, choose **Geometry states → Try an example → Door, shutter and sliding screen**. Click **Bake variants → Measured overlaps → Preview pose** to switch between measured combinations. The optional [three-group correction](docs/GeometryStates.md#three-overlapping-groups) reduced average held-out relative MSE from 0.09067 to 0.04695 over 128 traced poses in this room. Individual receivers still regressed. The raised shutter alone exceeded the proposed endpoint target.

To check the same target under four lamps, choose **Try an example → Sliding screen with four lights → Bake variants → Endpoint results**. [Refine endpoints](docs/GeometryStates.md#optional-endpoint-refinement) retrains only existing grid nodes. Two of 11 endpoints improved and nine were unchanged. The four-light raised shutter met the proposed target. The original screen scene still missed it. Three intermediate combinations showed slightly higher error.

Choose **Endpoint fit → [Balance endpoints](docs/GeometryStates.md#balance-endpoints)** to check the sum of the light layers after refinement. This lowered the original screen’s raised-shutter error from 1.712× to 1.420× the dedicated bake. Try the [Gallery](Examples/Gallery.nlightproject) example to rotate a display wing and slide a ceiling baffle.

When moving a surface changes most of the light in a room, try **Endpoint fit → [Condition decoder](docs/GeometryStates.md#condition-decoder)**. This trains the base pose and one alternative together. On Screen, the raised shutter reached 0.925× the dedicated error with the same file size. All 14 active endpoints in four examples met the proposed 1.1× target. Some intermediate poses became less accurate. Compare your own poses before exporting.

## Xcode

Open [NeuralLightStudio.xcodeproj](NeuralLightStudio.xcodeproj) directly. Select **My Mac** on Apple silicon. XcodeGen and a development team are unnecessary for local builds.

| Shared scheme | What to run |
| --- | --- |
| `NeuralLightStudio` | ⌘R opens the editor. Choose File → Open Demo. ⌘U runs the kit tests. Product → Archive includes the CLI. |
| `NeuralLightStudioCLI` | ⌘R runs `neural-light --help` in the debug console. Edit the Run arguments to try a command with an absolute sample path. |
| `NeuralLightStudioTests` | ⌘U runs the Swift Testing suite without opening a document. |

The static library target `NeuralLightStudioKit` contains the processing code used by all three schemes. It shares its sources with the Swift package. The checked-in project contains no machine-specific paths or signing team.

## Command line

```sh
swift build
cli="$(swift build --show-bin-path)/neural-light"
mkdir -p build
"$cli" inspect Examples/Sample.nlightproject
"$cli" preview Examples/Sample.nlightproject
"$cli" export Examples/Sample.nlightproject --out build/Example.nlight
"$cli" --help
```

[Engine guide](docs/Engine.md) · [Runtime](Runtime) · [Architecture and roadmap](docs/Roadmap.md) · [Contributing](CONTRIBUTING.md) · [Packaging](docs/Release.md)

## Project history

After an edit, choose **Keep History** to save undo and redo with the `.nlightproject` file. Use **Project History** in the toolbar to inspect edits, change the storage limit or relink a moved asset. Change a layer, a light setting or a training parameter. The separate lighting atlas and door correction files keep their own versions.

Open a writable copy of [History.nlightproject](Examples/History.nlightproject) to try it. Three edits are active. Choose **Edit → Redo** for “Double the rays per sample”, then undo to return to the saved state.

A project with history may contain deleted data. Use the [history commands](docs/STUDIO_PROJECT.md) to make a clean copy of the current content before sharing.

```sh
mkdir -p build
work=$(mktemp -d "$PWD/build/history-demo.XXXXXXXX")
swift build -c release --product neural-light
cli=.build/release/neural-light
"$cli" history init Examples/Sample.nlightproject --out "$work/Working.nlightproject"
"$cli" history verify "$work/Working.nlightproject"
"$cli" history extract "$work/Working.nlightproject" --out "$work/Current.nlightproject"
```

## Send to Game

Use **Send to Game** (⌥⌘L) to publish a snapshot into a local development channel. The [Studio Link guide](docs/STUDIOLINK.md) covers optional sending after save, file transfer and host acknowledgements. This tool supports `.nlight` fields and `.nlightcurves` sidecars. Validate the layer names against the active field before accepting a gain curve. The door patch format is separate.

To send an existing asset, substitute its path in `neural-light link send Room.nlight --channel preview --id sample`. Use the returned sequence number with `neural-light link status --channel preview --seq 1`. Run `./script/check_link.sh` for an isolated sender and C99 receiver check. The inspection receiver deliberately rejects updates.

## Local benchmarks

Run `neural-light bench` to record a local measurement. The [benchmark guide](docs/Benchmarks.md) explains how to compare measurements, combine histories and interpret alerts.

The CPU gate measures the independent held-out tracer and counts dark locations. The GPU gate records relative MSE and boundary error for the trained field and two probe baselines, model bytes, the median 1440p compute time and the peak RGB distance from the portable decoder. The GPU timing excludes display work and repeats the same held-out points.

## Verification

Run `swift test` for package checks. Run `./script/verify_xcode.sh` to test all three shared schemes and compare the standalone and embedded commands. On a Mac with a graphical login, `./script/test.sh` also builds the application, checks sample reproducibility and export, opens the sample in a dedicated instance and waits for a completed offscreen Metal frame and verified test process exit. Use a new output path for each export.

| Check | Evidence |
| --- | --- |
| Build | Swift package and Xcode application |
| Tests | [Test sources](Tests) and the local verification script |
| Device | The smoke check covers a Mac GPU frame. External hardware and host-game behaviour require separate testing. |
| Reference | See the [engine guide](docs/Engine.md) for methods, limits and reproducible checks. |

This is a source preview. Published binaries, when available, are distributed through GitHub Releases.

## License

[Apache License 2.0](LICENSE) · [NOTICE](NOTICE)
