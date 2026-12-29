# Baking indirect light

Open the example room in the app or supply a single static glTF 2.0 file with embedded base64 buffers and dense Float32 positions. The importer applies scene transforms and reads triangle indices and base colours. Bake skins into static geometry first. External buffers and compressed extensions are unsupported. Use metre units and orient surfaces toward the incident light.

Mirrored instances follow the [glTF winding rule](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html#instantiation). A reflection in a node or an ancestor reverses the triangle order for that instance so the receiver samples light on its intended side. Two reflections cancel. If you previously baked a reflected scene, reopen the original project and rebake the field and any geometry states. The embedded glTF stays unchanged.

The room is two metres across. At grid exponent 3, its finest cells measure 25 cm. Adjust the tall box to inspect occlusion. Up to 32 point emitters alternate warm and cool tints around the upper part of the scene. The warm and cool controls change the mix in the viewer without retraining. For imported geometry the lamp layout follows a cube surrounding the scene. To bake a real rig, [import point lights](Lights.md) and group them into layers. The room height control applies to the example only.

## Pipeline

1. Construct a median-split bounding volume hierarchy with subtree escape indices. A Metal kernel traces cosine-weighted rays at surface samples. It estimates a single diffuse bounce by sampling light at the hit point, testing a shadow ray per light. A missed ray contributes zero. Direct light belongs in the host renderer.
2. Withhold every seventh sample for evaluation. Train three trilinearly interpolated eight-channel grids together with a 39 → 32 → 32 → 3L decoder, where L is the number of lights. The remaining inputs are a nine-term real spherical harmonic basis of the normal and six position sine/cosine terms. The local C++ trainer uses a seeded shuffle, leaky ReLU, quantization-aware forward passes and Adam updates on a relative log-space residual.
3. Fit independent order-two spherical harmonic (SH) coefficients per light at probe locations using normalized least mean squares. The visibility variant also stores a mean surface position per probe and attenuates weights by normal-plane separation. This is a visibility approximation. The comparison packs complete probe planes in binary16 and uses the remaining budget for binary32 precision. [NLPG files](NLIGHT_FORMAT.md#nlpg-v1--equal-size-probe-baselines) occupy exactly the same number of bytes as the neural field.
4. Compare held-out predictions after summing layers, using total squared RGB residual divided by total reference squared RGB energy. The leak set uses the blocked interpolation paths described below. A separate boundary subset retains the original measurement within 4% of an outer face of the scene cube. The error view shows absolute RGB distance. The viewport adds a small display floor and tone maps values, separate from the measured linear data.

The example subdivides each input triangle into 196 samples. Larger meshes use a reduced sampling rate and cap the displayed surface set near 65,000 patches. The full geometry participates in ray tests. Large outdoor scenes may need smaller independent bakes. Separate bakes do not exchange light. Glossy transport remains outside scope. [Geometry states](GeometryStates.md) handle discrete moving occluders.

Thin details in large scenes can approach the precision limit of the normalized Float32 coordinates. If subdivision collapses a patch or reverses its face, the baker samples the original triangle once. Faces that collapse or reverse during normalization itself are excluded from both tracing and sampling. Bake a smaller region if those details matter.

## Command line

```sh
swift build -c release
cli="$(swift build -c release --show-bin-path)/neural-light"
mkdir -p build
"$cli" compare Examples/Sample.nlightproject
"$cli" train Examples/Sample.nlightproject --out build/Room.nlight
"$cli" inspect build/Room.nlight
"$cli" decode build/Room.nlight 1 0 1 0 1 0
```

Use `neural-light import scene.gltf --out scene.nlightproject` for custom geometry.

## Runtime format

[NLGT v1 and v2](NLIGHT_FORMAT.md) store little-endian Float32 and UInt32 scalars. The 64-byte header contains the four-byte magic, version, finest resolution in cells per axis, layer count, the three components of the world-space lower corner, cube extent, grid size in bytes, weight count, then six reserved words. Grid vertices are interleaved RGB-independent features in eight bytes per location. Grids run finest to coarsest and x changes fastest. The dequantization is byte / 127.5 − 1. Weights follow as row-major floats, one bias at the end of each row.

Include [nlight_decoder.h](../Runtime/nlight_decoder.h) and check `nl_validate` on an aligned buffer before decoding. Supply a unit normal, a position in metres and either one multiplier per light or a null pointer for full intensity. For Metal use [nlight_decode.metal](../Runtime/nlight_decode.metal) after CPU validation. The GPU function expects a valid gains buffer. File contents must remain immutable while decoding.

The tests compare independently compiled Metal and C99 decoders on 840 withheld positions, including nonuniform light gains. Use `swift test` on an Apple silicon Mac with Metal available. The numerical checks exercise a synthetic scene and do not establish quality on production assets.

## Interactive comparison

In Sample and Compare, the [reference tracer](CPUReference.md) can use Metal or an independent CPU implementation. Training retains the Metal samples. Select CPU to change the reference image, held-out error, leak set and error heat map in Compare. Choose **Export comparison** to retain the actual reference selection, current gains, measured models and geometry samples. This command always compares the base pose.

Compare keeps the CPU reference samples for each cached bake. Lamp gains remix those samples, while exposure and leak markers affect only the display. Changing geometry, the light rig or the ray count selects another bake. The previous image can remain visible during an update. If you cancel before the new settings are measured, choose **Retry** to refresh the comparison before exporting it.

Use **Scene** to change the room or import glTF. The inspector estimates the exact field byte count from the grid exponent and light count before a bake. **Sample** colours patches by the warm channel of the first layer. **Train** fits the field and plots the epoch loss. Use **Start Run** to explicitly retrain. The app caches the two most recently used fields in memory and reuses them while the camera, exposure and individual lamp gains change. A cancelled epoch discards the unfinished model.

The app keeps finished fields and doors in `~/Library/Application Support/Neural Light Studio/Trained Results`: every one from **Start Run**, and those it trains by itself when they took 5 seconds or longer. A project with the same scene, lights and training settings gets its field back without training, also after a restart. The project's name, lamp gains, exposure and layer names make no difference to a field. A door also depends on the gains. The project file doesn't change. The folder holds 100 results or 1 GB. Above that, exported results go first, by themselves. The app asks before it moves a result that was never exported to the Trash. **Send to Game** doesn't count as an export. A damaged result is renamed and never read. Closing a window or quitting while a training runs asks first, for the app's own trainings after 5 seconds. Baked geometry states are not kept: closing their sheet asks first if the bake took more than 5 seconds and was not exported. The command line keeps nothing and asks nothing.

**Compare** splits the same camera between two selectable methods. Drag the divider or use the Wipe slider. Toggle **Show leak set** to inspect the actual receiver positions in orange. The table reports CPU milliseconds for one evaluation of every sampled patch, including Swift call overhead. This is independent of display refresh rate. **Profile GPU** measures each decoder separately. The viewport reports nanoseconds per query in left-to-right order. **Export** writes the field alone or a folder with the runtime sources and reports. For a project with geometry groups, the Export workspace writes the independently fitted states.

**Split** projects the mesh once. The divider selects the colour source at a drawable pixel boundary and reuses both buffers as you drag. Orbiting keeps each patch's colour fixed. **Error** maps the RGB distance between the neural field and the selected reference before exposure and surface tint. Zero is dark blue, 0.25 is orange and 1 or greater is yellow. **Probes** uses the right-hand probe selection or defaults to SH order 2 with visibility when that side shows a different kind of result.

Additional CLI operations include `scan <project>`, `sample <project> --out samples.f32`, `probes <project> --out probes.f32` and `export-decoder --out <directory>`. Raw sample rows contain a normalised XYZ position, a unit XYZ normal, then one RGB triplet per light. Probe rows contain nine coefficients per colour per light, X fastest. Both raw arrays are little-endian Float32 and require their project metadata. Both commands need a new output path and refuse to replace a file.

## Equal-size comparison

In a checkout, run the following from the root. The packaged CLI also works from another directory when its Runtime folder is present.

```sh
mkdir -p build
cli=.build/release/neural-light
"$cli" compare Examples/Sample.nlightproject --cpu --gpu --out build/Compare
"$cli" inspect build/Compare/Order2.nprobe
"$cli" decode build/Compare/Order2.nprobe 1 0 1 0 1 0
```

Use a new folder. `--cpu` selects independently traced targets for evaluation. The same training rows from Metal are used in all four fits. `--gpu` runs seven measured 2560 × 1440 compute passes per method after one warm-up and checks each unique sample against C99. It can be omitted for interactive work. `--json` prints the same record as Visibility.json. Comparison.json retains the array of methods. The package includes the four files that were sampled, with C and Metal decoders. The separate raw `probes` command and existing benchmark identifiers keep their original cubic Float32 grids for historical comparisons.

For every held-out receiver, find the eight interpolation neighbours of a shared grid of cell centres with the same resolution as the finest neural level. Clamp the stencil to the cube. Trace from the receiver to each centre with positive weight against the full scene. Ignore intersections within 0.00005 scene extents of either endpoint. Sum the weights of the occluded segments. A sum above 0.000001 puts the receiver in the leak set, regardless of its brightness or which predictor is being tested. This marks risk of cross-wall interpolation. Actual overestimation is reported separately as **Excess Y**, the mean positive difference in linear luminance on that set, with RGB weights 0.2126, 0.7152 and 0.0722. An empty set or zero reference energy gives no relative error measurement. Visibility.json records the positions, normals and blocked weights.

### Apple M5 measurements

On the example room with two lamps, all models occupied 17,248 bytes. The shared stencil identified 396 of 840 held-out positions. The old outer boundary contained 322. This Release run used independently traced CPU references. Timings cover the shader only and depend on other load.

| Method | Held-out relative MSE | Leak-set relative MSE | Excess Y | GPU ns/query |
| --- | ---: | ---: | ---: | ---: |
| Neural field | 0.00604 | 0.00390 | 0.00711 | 2.41 |
| SH order 2 | 0.03076 | 0.02291 | 0.02169 | 2.91 |
| SH 2 + visibility | 0.03646 | 0.02763 | 0.02402 | 3.05 |
| SH order 1 | 0.01822 | 0.01399 | 0.01653 | 1.42 |

Order 1 was faster here. The simple mean-position visibility heuristic made order 2 less accurate in this room. On the [shutter scene](../Examples/Shutters.nlightproject) only 24 of 560 validation receivers were flagged. Their relative errors were 0.01487, 0.08537, 0.08600 and 0.06605 in the same method order. The independent CPU and Metal probe decoders agreed within 0.000002 RGB distance on 10,080 queries spanning three grids and 1, 2, 8 and 32 layers. These are generated fixtures.

## Decoder timing and cancellation

Run `neural-light profile-decoder Examples/Sample.nlightproject` from the repository root or run the shipped executable alongside its Runtime directory. This compiles the portable shader, warms up once and times seven GPU submissions using Metal command-buffer timestamps. It repeats the held-out positions and normals to fill 2,560 × 1,440 points. The JSON report includes every timing, median milliseconds, nanoseconds per point, the device and the maximum Euclidean RGB distance from the C99 decoder. Sampling, training, rendering and display synchronisation are outside this measurement.

On an Apple M5 with the two-layer demo, five interleaved runs gave a median of 15.854 ms for the original scalar decoder and 10.535 ms for the four-row implementation. Peak RGB distance from C was below 0.000001. The demo repeats 840 unique points. This test cannot establish viewport frame rate on a full scene.

Light sampling uses bounded Metal submissions with a cancellation check between them. The original global row index seeds each direction. A regression test compares a single dispatch with seven unequal batches over the same 251 positions and all eight lights.

## Layer budget study

The [curve example](Curves.md) changes lamp gains with no retraining. The runtime and app use the same deterministic C99 evaluator. Keep a v1 project copy before moving above eight lamps. The [format guide](NLIGHT_FORMAT.md) describes the v2 limit and a return to eight lamps.

Run `neural-light layer-study Examples/Sample.nlightproject` with a release build. The study traces 32 emitters once, sums the raw per-surface targets in adjacent groups of four, two or one, then fits each representation using the same positions and withheld subset. It returns per-layer relative mean squared errors, error with all gains at one, CPU time for a million field queries, and GPU timings. Per-layer entries are null when the reference is dark. The CPU timing includes the Swift call into the portable C decoder. The 1440p workload repeats held-out points.

One Apple M5 run used the sample room, 840 held-out points, 32 rays per sample and six epochs. These measurements describe this fixture. They do not establish frame rates in a game.

| Layers | Field bytes | Summed relative MSE | CPU seconds per million | Median GPU ms |
| ---: | ---: | ---: | ---: | ---: |
| 8 | 19,624 | 0.00454 | 1.285 | 16.53 |
| 16 | 22,792 | 0.00442 | 1.612 | 16.42 |
| 32 | 29,128 | 0.00453 | 2.080 | 23.63 |

The 32-layer model offers independent gains with a larger field and higher decode time. Summed error did not consistently improve with layer count. The largest observed C versus Metal RGB distance in this study was 0.00000514.

## Photo comparison (exploratory)

The Light Reference iPhone app photographs a real room as linear HDR with known lamps, a camera pose and a scanned room. Three commands use such a capture. The capture format is described in [the fixture notes](../iOS/docs/FIXTURES.md).

```
neural-light import-capture Room.lightreference --project Room.nlightproject
neural-light render-view Room.nlightproject --camera camera.json --out view.f32 --direct
neural-light compare-photo Room.nlightproject captures/Room.lightreference --shot 01 --out compare
```

`import-capture` checks every hash in the capture, copies the folder to `captures/` beside the project and records it as a reference of kind `capture`. The project must keep history. The app's File > Import Capture… does the same.

`render-view` renders the bake from one camera on the CPU. Indirect light comes from the [CPU reference](CPUReference.md), or from an exported field with `--field`. `--direct` adds each light's direct term with one shadow ray, using the same falloff, cone and layer as the bake. Surfaces are matte: radiance is base colour × light. The output is a linear `.f32` image with the project's layer gains. Rays that leave the scene are flagged as no data.

Both commands require a recorded camera pose. `--align` moves that pose from the capture frame into the room. If `poseSource` is `none`, choose a tracked shot. Camera and alignment matrices must be right-handed, with rotation and translation in metres. For photo comparison, `camera.json` must describe the original merged `radiance.f32` dimensions. Use `--width` to reduce the photo and its intrinsics together.

Both commands keep a separate image for each light layer. With `--field`, the CPU checks the file and layer count even when every ray misses the scene. It evaluates the neural field once per surface hit to get all layers together. For NLGT v3 files the camera sees the base state. If a field produces non-finite radiance or the light mix overflows, the command stops before writing the image.

`compare-photo` fits one positive scale per active layer so the render matches the photo. The fit is least squares on the logarithm of each colour channel, over pixels that are valid in the photo, hit the scene, and are white in the optional `--mask` image (mark glossy and emissive surfaces black). Layers whose lamps the capture records as off are left out. It reports the fitted scales, the median absolute log2 error in stops, the share of pixels within one stop, and writes an error image with `--out`. `--bench` appends three `studio.bench` records with gate `photo-compare` and no threshold. `--align points.json` applies a rotation and translation fitted from three or more point pairs, `{"pairs": [{"capture": [x,y,z], "room": [x,y,z]}]}`, for a project whose room was not built from the capture's own scan.

Two lights can produce a perfect combined image even when their individual gains cannot be measured. Before fitting multiple layers, the app and CLI check whether the selected RGB samples distinguish them. The check normalizes each layer’s share of the light across these samples, so a dim layer can still be distinct. It compares each layer with the best linear combination of **all other fitted layers**, regardless of their order. If the remaining difference is at most 0.01% of the layer’s response length, comparison stops before writing results. Include more matte surfaces, use a different shot, or merge layers that always illuminate the scene in the same proportions.

The comparison is exploratory and its output says so. The bake models one diffuse bounce with a non-physical falloff in relative units, and the photo's camera has its own response. A large error measures the distance between that model and a room. A real photograph has no pass mark.

### Recover known lamp scales

Open [Room.nlightproject](../Examples/LampCalibration/Room.nlightproject) and choose **Compare → Compare Reference Photo… → Choose Capture…**. Open [Room.lightreference](../Examples/LampCalibration/Room.lightreference) directly. Use **Direct light**, **64 px** or wider and the CPU reference with no mask or alignment file. Compare each shot. **Save Comparison…** writes the report and three images to a fresh folder.

Run the same check with `neural-light` on your PATH, from the folder containing `Examples`.

```sh
room=Examples/LampCalibration
base=${TMPDIR:-/tmp}
out=$(mktemp -d "${base%/}/LampCheck.XXXXXXXX") && (
  set -e
  for shot in 01 02 03; do
    neural-light compare-photo "$room/Room.nlightproject" "$room/Room.lightreference" \
      --shot "$shot" --out "$out/$shot" --bench "$out/metrics.jsonl"
  done
  echo "$out"
)
```

The sample uses a two-metre room and two named point lights imported from the capture's glTF assets, one per layer. The CPU reference traces 16 rays per query and adds direct visibility. A fixed camera samples 64 × 48 pixels. The generator multiplies the rendered layers by known gains, perturbs the sensor response by up to 2% per channel and rounds each exposure to 16 bits. It forces one saturated pixel and one dark pixel. The same HDR merger as Light Reference combines three brackets at 1/32, 1/4 and 2 seconds at ISO 100. All nine synthetic brackets are included.

The Mac Debug app's embedded CLI and standalone CLI produced identical JSON for each shot on 15 December 2026. Every fitted pixel was within one stop.

| Shot | Warm target → fit | Cool target → fit | Fitted pixels | Largest relative error | Median absolute error (stops) |
| --- | ---: | ---: | ---: | ---: | ---: |
| 01 | 2.5 → 2.499094 | 0.4 → 0.399883 | 2,779 | 0.036223% | 0.009811 |
| 02 | 2.5 → 2.499596 | Off | 2,767 | 0.016169% | 0.009882 |
| 03 | Off | 0.4 → 0.399966 | 2,620 | 0.008572% | 0.010383 |

Only after the fit does the reader check `calibration.json`, a hashed `synthetic-truth` payload. Version 1 lists the canonical project SHA-256 and expected gains by shot in layer order. Zero means off. Each lit layer must contain one named lamp and report a scale. The optional `calibration` result records the expected gains, absolute relative errors, maximum error and both test limits. The synthetic check passes below 1% maximum relative gain error **and** 0.05 stops median error. The benchmark adds `light.photo.maxRelativeScaleError` as a fraction with no threshold.

Editing the project, reducing the resolution, selecting a neural field, disabling direct light or changing the mask or alignment leaves the fit available for exploration and skips the controlled check. Keep the original [brightness ramp](../iOS/Fixtures/Sample.lightreference) for testing unmatched names with [Sample.nlightproject](../Examples/Sample.nlightproject). It deliberately fits all layers with a warning.

To regenerate from source, set `NEURAL_LIGHT_CALIBRATION_OUT` to an **unused absolute directory** under an existing folder and run `swift test -j 3 --filter pairedLampCalibrationReplaysThreeShots`. Without that variable the test uses temporary storage. Run `swift test -j 3 --filter pairedLamp` to also verify the shipped brackets and the deliberately incorrect targets. Changing the expected gain must leave the fitted image and coefficients identical while failing the synthetic check.

The renderer generates both sides of this control, so it cannot test the physical falloff, camera response or real-room appearance. Those need a stationary camera, each real lamp separately and both together, an aligned room scan and a comparison against a trained field. See the [device checklist](../iOS/docs/DEVICE_CHECKS.md).

### Compare in the Mac app

Select **Compare → Compare Reference Photo…**. Choose a saved project capture or open a `.lightreference` folder from Files or the [local inbox](PhoneLink.md). The inspector lists shots from the manifest and checks linked captures against the saved history pin. **Compare** verifies every payload hash and checks that the manifest still matches the shot list you reviewed. If the capture changed, select it again, even if the name and shot numbers are unchanged. For a changed project reference, check its link in Project History first. The current scene includes unsaved edits. Choose a shot with a recorded pose, set the maximum render width and choose whether to include direct light.

Open **Field, matte and alignment** to load a trained `.nlight`, a PNG matte or alignment points. Without these files, the studio uses its CPU reference, all eligible surfaces and the original camera coordinates. Photo and scene coordinates must agree. The first run can be slower for a large scene or many layers. The width presets limit the size of the interactive comparison. The CLI accepts 8–2,048 pixels.

For best results, paint the matte at the merged photo’s resolution. Leave diffuse surfaces white and mark reflections and visible lamps black. The Mac samples the mask at each source pixel’s centre before reducing the photo. Each comparison pixel averages only valid, unmasked light, weighted by the area each source pixel covers. At least half the area must qualify. This keeps a bright masked reflection from spilling into the fitted lamp strengths at smaller comparison widths.

The error map is white at equal luminance. A brighter photo appears red and a darker photo appears blue. Full colour means at least two stops of difference. Grey pixels do not enter the fit. Read the median absolute error in stops and the fitted layer scales beside the map. No project light is changed. **Save Comparison…** creates a fresh folder with `report.json`, `error.png`, `error.f32` and `render.f32`. The CLI uses the same writer. A synthetic 32 × 24 comparison produced byte-identical files from the inspector’s model and the command line. Use `--bench` on the command line to record a benchmark.

### Reproduce both quality reports

After building the release CLI, run `./script/quality.sh build/quality-review` with a fresh destination.
The room and shutters folders each contain a readable `Quality.md`, the raw per-receiver evidence
in `Visibility.json`, and the exact four decoder inputs. The app’s comparison export writes the same
summary. GPU columns are blanked with a dash when timing is disabled. Comparing different storage budgets
or repeated methods fails the export before the destination is published.
