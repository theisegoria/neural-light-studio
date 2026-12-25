# Bake a door and a shutter in the same room

Open [Shutters.nlightproject](../Examples/Shutters.nlightproject). In **Scene**, choose **Geometry states** (⇧⌘G), then **Bake variants**. From an empty document choose **Try an example → Try door and shutter** first. Drag Open or Ajar to swing the door. Drag Raised to move the shutter independently. Unchanged deliberately has no effect. The right pane previews receiver lighting and shows the size of each patch. The moving meshes use a neutral material preview.

**Export states** saves a new folder with the model, a comparison report and C99 and Metal decoder sources. **Apply** records the configuration as one undoable project change. Loading the example replaces the current scene only on Apply. Cancel discards the draft. Save the document to keep the groups. With groups enabled the Export workspace also writes this package. Save Field exports only the model. The ordinary scene, training and comparison views describe the base pose.

## Reproduce the bake

Run these commands from the checkout on an Apple silicon Mac. The second and third commands create a new output directory.

```sh
swift build -c release --product neural-light
mkdir -p build
out=$(mktemp -d "$PWD/build/scene.XXXXXXXX")
cli=.build/release/neural-light
"$cli" import Examples/Shutters.gltf --out "$out/base.nlightproject"
"$cli" state-nodes "$out/base.nlightproject"
"$cli" states "$out/base.nlightproject" --groups Examples/Shutters.json --out "$out/room.nlightproject"
"$cli" state-bake "$out/room.nlightproject" --out "$out/States"
model="$out/States/States.nlight"
"$cli" inspect "$model"
"$cli" state-decode "$model" 1,0,0.5,0 0.7 0 1 0 1 0
"$cli" state-decode "$model" 1,0,0.5,0 0.7 0 1 0 1 0 --latent
cc -std=c99 -I "$out/States" Examples/state_decode.c -lm -o "$out/read"
"$out/read" "$model" 1 0 0.5 0
```

The four weights follow the inspection order of Open, Ajar, Raised and Unchanged. The last command uses the same floor receiver, upward unit normal and unit lamp gains as the first decode. All zero weights select the imported pose. Choose one nonzero weight per group at most. The host drives the weights and moves the meshes. See the [file layout and Metal bindings](NLIGHT_FORMAT.md) for buffer ownership and validation.

## Check endpoint quality before export

Enable **Require passing endpoints to export** in Geometry states, or append
`--require-endpoints` to `state-bake`. Each variant with changed cells needs a measured
relative MSE no greater than 1.1 times its dedicated bake on the same held-out receivers.
With **Condition decoder**, the base must pass too. Variants with no changed cells are exempt.
The CLI lists failed or unmeasured poses and exits before creating an output folder.
The editor option applies only to **Export states** in the current sheet. It is not saved
with the project and does not change the main Export workspace or Save Field.
With the option off, you can still export a study for diagnosis. The check applies to single
endpoints and leaves the intermediate and overlapping pose measurements separate.

## Inspect a pose

After baking, set the variant sliders and choose **Inspect pose…**. The studio freezes those weights and traces a new CPU reference through the posed scene. Closing the sheet returns to the sliders. The measurement uses the same stationary, held-out receivers as the bake. Neither the CPU observations nor the inspection settings change the trained field.

1. Choose **Ordered** to check the normal output blend or **Latent** for the alternative. **Corrected** appears when the bake contains a fitted correction file.
2. Choose **Blocked paths** for receivers where geometry interrupts the probe interpolation stencil, or **Overlapping patches** for samples inside at least two active patch masks. **Worse than ordered** shows receivers with greater RGB error under the selected alternative. It can expose local regressions even when the overall error falls.
3. Select a row in the ranked table. The ring marks its projected position, including behind an occluder. Drag to rotate. Double-click to reset. The map cuts away rear faces for inspection. Grey areas include the moving objects, unmeasured surfaces and samples outside the current filter.
4. Switch between **RGB error**, **CPU reference** and **Decoded**. The last two show linear irradiance after exposure and tone mapping, with no albedo or extra directional shading. Orange means the prediction is brighter, blue means darker. ΔRGB is Euclidean distance in linear RGB. ΔY is the signed difference in luminance. Colour intensity follows the square root of ΔRGB and saturates at the 95th percentile across all methods and receivers for the pose.
5. **Check Metal** compares each Metal kernel with its C99 result at every held-out position. The app flags peak RGB distance of 0.0001 or more. **Save pose report…** writes all methods and receivers, including node numbers, world coordinates in metres, normals, active row indices, blocked weights, predictions and reference RGB. A report can reveal scene layout and variant names. Review it before sharing.

### Reuse a saved bake

The same comparison is available on the command line. The last command adds the optional Metal check. If the peak difference reaches 0.0001 the command writes the report and exits with an error. Leave off `--metal` for CPU-only evaluation. Each report needs a new file name.

~~~sh
swift build -c release --product neural-light
cli=.build/release/neural-light
mkdir -p build
work=$(mktemp -d "$PWD/build/pose.XXXXXXXX")
project=Examples/Screen.nlightproject
"$cli" state-bake "$project" --out "$work/States" --condition-decoder --corrections
"$cli" state-compare "$project" "$work/States" 0.3,0.79,0,0.56 --out "$work/Partway.json"
"$cli" state-compare "$project" "$work/States" 1,1,0,1 --out "$work/Open.json" --metal
~~~

Supply one weight per variant in file order and at most one nonzero weight per group. A fresh `Report.json` includes SHA-256 checks for the embedded glTF and ordered groups, the rig and grid configuration, the NLGT field and any correction companion. The command verifies them before tracing. A report made before these checks were introduced requires another bake. Changing the project’s gains, exposure or reference ray budget still permits reuse. The runtime file formats stay the same.

The `neurallight.pose` JSON report records the actual weights, gains, rays and per-method statistics. Relative MSE divides summed squared RGB error by summed reference energy. A zero-energy reference has no relative score. Empty selections have no statistics. Mean excess Y averages only the positive component of the luminance difference over the entire selection, including zeros. An obstructed path indicates a possible leakage location. Judge it against the measured error and excess Y.

### Measured poses

These Release results use **Condition decoder** and **Fit lighting corrections** on Apple M5. Shutters and Screen use 32 rays per receiver, ScreenRig uses 48 and Gallery uses 24. The three error columns are relative MSE over all held-out receivers. The last column counts corrected samples with greater RGB error than ordered output.

| Example | Variant weights | Blocked | Ordered | Latent | Corrected | Worse |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Shutters | 0.56, 0, 0.75, 0 | 27 | 0.007762 | 0.009329 | 0.005886 | 172 / 448 |
| Screen | 1, 1, 0, 1 | 96 | 0.361175 | 0.361175 | 0.065513 | 88 / 448 |
| ScreenRig | 0.6, 0.4, 0, 0.7 | 55 | 0.019052 | 0.026308 | 0.014814 | 182 / 448 |
| Gallery | 0, 0.65, 0.8 | 420 | 0.021521 | 0.026444 | 0.017545 | 394 / 840 |

Screen’s 96 blocked receivers still had relative MSE 0.355843 after correction. The error over the whole scene hides that concentration. The C99 and Metal decoders agreed within 0.00000058 across 6,552 comparisons. That figure checks decoder agreement only. Retraining under a different compiler configuration can change the fit, so compare methods on the same saved files.

## Author a group

Use an embedded glTF with at least two mesh nodes. Select one or more mesh nodes per group and leave at least one stationary receiver. The original pose is the base for each group. The [editable group list](../Examples/Shutters.json) uses node indices from the glTF. A positive yaw applies a right-handed rotation about world Y at the specified pivot. Translation follows rotation. Pivots and offsets use metres. A weight of 0.5 previews half of the rotation and translation. Move groups earlier or later to set the order for overlapping lamps. A later replacement at full weight takes precedence.

Names fit 31 UTF-8 bytes. A file supports up to 64 non-base variants in total. Pass an empty JSON array to `states` to clear the groups. Ordinary projects keep their v1 or v2 format. Grouped projects and runtime fields require v3 readers. Project history is optional. When history is enabled, write the new project beside the source to preserve relative links. Applying unchanged groups keeps pending redo steps.

## How to read Report.json

### Optional endpoint refinement

**Endpoint fit → Refine endpoints** in the geometry editor or `state-bake --refine-endpoints` requests one additional native fit after the ordinary latent patch. The field, companion schemas and endpoint target remain unchanged. The ordinary bake is the default. Refinement can be combined with **Fit lighting corrections** or `--corrections`. Fit a fresh companion for the final field.

Each patch starts at the ordinary quantised solution. The extra fit uses only its active training receivers. Hold every fifth one (starting at zero) aside to choose a checkpoint. These receivers participated in ordinary training. They are separate from the external held-out set of every seventh stationary receiver starting at three. Skip refinement with fewer than five training rows. No held-out values or preview gains enter checkpoint selection.

For the remaining rows, optimise linear RGB for the affected lamps using the same frozen decoder, quantised forward pass and Adam updates. A negative logit with positive target can still recover. Clamp the exponential argument to 0…16 for the derivative and cap individual gradients at magnitude 16. Use a grid learning rate of 0.003 with linear decay, two extra passes per configured base epoch and a maximum of 18. Freeze every node absent from the ordinary patch. Retain only the checkpoint with the lowest mean squared linear error across affected lamps on the reserved training rows. Ties keep the earlier solution, including the unrefined input.

The extra fit stores no new runtime data. `refinement` in each fitted report row records the split, selected pass and before/after training-check scores. Pass zero retains the ordinary patch. `boxUnrefined` gives the ordinary held-out error over the same full box as `boxFitted`. The independent dedicated bake and its proposed 1.1× test are unchanged.

In **Geometry states**, choose **Try an example → Sliding screen with four lights**, then **Bake variants → Endpoint results**. Each endpoint row shows the selected pass, receiver count and errors in the original, final and dedicated bakes. The panel flags an increased error separately from a missed target. **Measured overlaps** compares ordered and corrected decoding at full weight. Compare intermediate pose results between exports in `Report.json`.

For the equivalent command-line study, build the Release CLI first. In the mounted distribution use `cli="$PWD/Command Line/neural-light"`.

```sh
cli=.build/release/neural-light
out=$(mktemp -d "${TMPDIR:-/tmp}/refine.XXXXXXXX")
for name in Shutters Screen ScreenRig; do
    "$cli" state-bake "Examples/$name.nlightproject" --out "$out/$name" --corrections
    "$cli" state-bake "Examples/$name.nlightproject" --out "$out/$name-refined" \
        --corrections --refine-endpoints
done
```

The [ScreenRig project](../Examples/ScreenRig.nlightproject) uses the [four-light rig](../Examples/Lights.gltf) on two layers with 48 rays. The door swings 65°, the shutter rises 18 cm or slides 42 cm and the screen travels 72 cm. It reuses the [Screen room](../Examples/Screen.gltf). These fixtures share geometry and do not establish generalisation to another building.

| Raised endpoint | Selected pass | Original | Final | Dedicated | Final / dedicated | Within 1.1× |
|---|---:|---:|---:|---:|---:|---|
| Shutters | 0 | 0.004584 | 0.004584 | 0.004642 | 0.987 | Yes |
| Screen | 11 | 0.026539 | 0.023393 | 0.013666 | 1.712 | **No** |
| ScreenRig | 12 | 0.012043 | 0.009416 | 0.009470 | 0.994 | Yes |

These Release results use all 448 held-out receivers in the box for each raised pose. The four-light result crossed the target. The original Screen miss remains. Across the 11 nonempty endpoints, two improved and nine stayed unchanged. The idle shutter in Shutters still emits no patch. The 55 single-variant pose comparisons improved in eight cases and were unchanged in 47.

Across 460 checks of the final corrected decode, 157 improved, 300 stayed unchanged and three worsened. All three regressions were in ScreenRig at full door travel, 25% shutter lift and 25%, 50% or 75% screen travel. The largest increase in relative MSE was 0.000061. The unchanged sidecar budget is 4,312 bytes for both screen examples and the resulting Shutters sidecar still uses 2,912 bytes. Repeating both the Screen and Shutters bakes reproduced their field and correction bytes exactly. Keep both files from a single export together.

The C99 and Metal decoders also read the two refined screen fields directly. Five poses on a 1,024-point grid across the floor and partition gave 10,240 corrected queries in total. Peak RGB distance was below 0.000000394. These are numeric comparisons on synthetic inputs. They do not establish visual quality in a game.

### Balance endpoints

Choose **Scene → Geometry states → Endpoint fit → Balance endpoints** to check how the light layers add together. This mode includes **Refine endpoints**. The ordinary fit remains the default. Choose **Try an example → Gallery with a ceiling baffle** to try it with the three-light [Gallery project](../Examples/Gallery.nlightproject). The [glTF](../Examples/Gallery.gltf) and [group recipe](../Examples/Gallery.json) are also included. Rotate the display wing by opening or reversing it and slide the baffle across the ceiling. Keep at most one variant per group active.

Choose **Bake variants → Endpoint results**. Compare **Original**, **Before balance** and **Final** at the same held-out receivers. **Balance pass** appears only for eligible variants. Pass zero keeps the refined input. Any new correction file belongs to this export. Use both files together.

```sh
cli=.build/release/neural-light
out=$(mktemp -d "${TMPDIR:-/tmp}/balance.XXXXXXXX")
for name in Screen ScreenRig Shutters Gallery; do
    "$cli" state-bake "Examples/$name.nlightproject" --out "$out/$name-refined" \
        --corrections --refine-endpoints
    "$cli" state-bake "Examples/$name.nlightproject" --out "$out/$name-balanced" \
        --corrections --balance-endpoints
done
```

Only endpoints with a selected refinement pass, two or more affected layers and at least 25 active training receivers qualify. The extra step uses the same training split and a frozen decoder. It leaves untouched nodes frozen. Count all light layers when computing the pass budget. Divide 262,144 by the number of training receivers times the layer count, round down and cap at 32. A zero budget skips the step.

For each colour channel let $e_k$ be the prediction error in one affected layer and $N$ the number of affected layers. The loss adds $\sum_k e_k^2$ and $(\sum_k e_k)^2/N$. The first term measures the individual lights. The second penalises errors that add up when all of them are on at unit gain. Preview gains and external held-out receivers never enter the fit.

Each pass accumulates the gradient in receiver order over the fit rows. Divide each node's gradient by one plus the sum of its squared interpolation weights. Normalise the resulting vector to a length of 0.5, decaying linearly through the pass budget, and add 0.6 times the preceding update. Evaluate the quantised result on the reserved training rows. Select the lowest mixed error that also keeps mean squared error across individual layers at or below its input value. Ties keep the earlier fit. This check does not guarantee an improvement at other gains, poses or receivers.

In `Report.json`, `balance` holds training-check error for individual layers and their sum before and after the selected pass. `boxBeforeBalance` and `boxFitted` compare actual held-out relative MSE at project gains. The original 1.1× comparison against a dedicated bake still uses the entire box.

On the original Screen fixture the raised shutter selected balance pass 31. Across 448 held-out receivers, relative MSE fell from 0.0233931 after refinement to 0.0194006. The dedicated fit scored 0.0136665. The resulting 1.420× ratio **still exceeds 1.1×**. Open, Retracted and Slid stayed unchanged. Four of 20 single poses and 80 of 208 corrected comparisons improved, with the remaining aggregate scores unchanged. The field stayed at 34,156 bytes and the correction file at 4,312 bytes. These are synthetic CPU measurements for Screen.

### Condition decoder

Choose **Scene → Geometry states → Endpoint fit → Condition decoder**. Enable **Fit lighting corrections** if you want to test overlapping poses. After **Bake variants**, open **Endpoint results** to see which variant trained with the base. Check the error for the base as well as the endpoints. Use **Export states…** to save this bake. The fit setting is local to the editor. A regular project export still uses the standard fit.

~~~sh
cli=.build/release/neural-light
out=$(mktemp -d "${TMPDIR:-/tmp}/joint.XXXXXXXX")
for name in Screen ScreenRig Shutters Gallery; do
    "$cli" state-bake "Examples/$name.nlightproject" --out "$out/$name-balanced" \
        --corrections --balance-endpoints
    "$cli" state-bake "Examples/$name.nlightproject" --out "$out/$name-joint" \
        --corrections --condition-decoder
done
~~~

The extra trace scores each variant at full weight on the **training receivers only**. A variant qualifies if at least one lamp changes by more than 2% of the base RGB norm at a receiver, with a 0.001 floor. The largest sum of squared RGB changes across receivers and lamps wins. Author order breaks ties. The ranking ignores preview gains. If nothing qualifies, the ordinary base stays intact.

The trainer starts two copies of the latent grids and one shared decoder. Each epoch shuffles the base and selected training rows together. Each row updates its own grids and the common weights. The second grid set is discarded. The trainer then freezes the decoder and fits the variant patches, including the usual refinement and eligible balance passes. This costs extra tracing and training time. The NLGT v3 and NLRC file layouts are unchanged. Export a fresh companion for the trained field.

In `Report.json`, `conditioning.squaredChanges` follows the variant table. `selectedRow` is zero-based and absent if no pose qualifies. `baseFitted` and `baseDedicated` use all held-out stationary receivers. Each variant compares `boxFitted` with `boxDedicated` on its full bounding box. The proposed limit is 1.1 times the relative MSE of the independent bake. A zero-energy reference has no relative score. Compare separate reports to see the effect of joint training. **Original** in the panel means the patch before refinement with the current decoder.

The following Release runs use the four example projects at their saved settings. Each active endpoint and each base improved over **Balance endpoints**. The idle Shutters variant emitted no patch. The maximum ratio in the table covers active endpoints only.

| Scene | Selected variant | Base ratio | Endpoints within target | Maximum ratio | Field bytes | Correction bytes |
|---|---|---:|---:|---:|---:|---:|
| Screen | Shutter / Raised | 0.869 | 4 of 4 | 0.925 | 34,156 | 4,312 |
| ScreenRig | Shutter / Raised | 0.600 | 4 of 4 | 0.560 | 33,940 | 4,312 |
| Shutters | Shutter / Raised | 0.941 | 3 of 3 | 0.812 | 30,853 | 2,912 |
| Gallery | Baffle / Shifted | 0.947 | 3 of 3 | 0.951 | 34,321 | 4,404 |

Field and companion sizes matched the balanced exports in every case. On Screen's 448 held-out receivers the raised shutter improved from 0.0194006 to 0.0126398 against 0.0136665 for the dedicated bake. Across the four reports, 68 of 70 single-variant rows improved. Screen at half lift worsened from 0.061127 to 0.063022 and Shutters at three-quarters Open from 0.005487 to 0.005505. The single-variant rows include the repeated base at zero weight. Of 504 corrected comparisons, 485 improved and 19 worsened, all on Screen. The largest increase was 0.001772 or less. These are aggregate errors over synthetic receivers. They cannot establish quality in an unrelated level.

The conditioned Screen test exercised the C99 and Metal decoders on 10,824 queries across eight poses, including ordered blending, latent blending and corrected output. Peak RGB distance was below 0.0000005 in this Release run.

### Ordinary fitting and evaluation

The CPU tracer uses the same stationary queries for every pose. Every seventh receiver is held out. For each variant the trainer keeps cells where at least one training lamp changes by more than 2% of its local RGB norm, using 0.001 as the floor. It fits the latent grids for three times the base epoch count while the decoder stays fixed. The export stores the base once. Independent full models trained for comparison are discarded. No model per combination is required.

The table gives relative mean squared error on **every held-out receiver in the bounding box** for a Release build of the example. The proposal allows up to 1.10 times the error of a separate full bake. The report also separates active cells from the whole box. For Ajar, 443 of the 448 receivers are active.

| Pose | Receivers in box | Patched | Separate bake | Extra bytes before directory |
| --- | ---: | ---: | ---: | ---: |
| Open | 448 | 0.004938 | 0.005779 | 4,343 |
| Ajar | 448 | 0.004980 | 0.005618 | 4,343 |
| Raised | 448 | 0.004584 | 0.004642 | 4,343 |
| Unchanged | 0 | — | — | 0 |

The 17,248-byte base grows to 30,853 bytes with four 144-byte rows and three patches. The host expands these to 86,240 bytes of prepared fields. At 448 receivers shared by Open and Raised, activating both reduced error from 0.02937 to 0.01366. Interaction error remains because each group was trained independently.

Each active row has five comparisons from 0% to 100% against traced poses. At 45° on Open the ideal interpolation of traced endpoints measured 0.00161, output blending 0.00585 and latent blending 0.00624. One M5 run took 0.562 ms to blend outputs across 448 samples. Latent sampling took 0.280 ms plus 0.159 ms for preparation. These are individual CPU measurements. They exclude scene updates, training and presentation. Rebuild the experimental buffer when weights change. A prepared replacement affecting every lamp needs one decode. Partial lamp masks can still require the base or preceding rows.

The C99 and Metal implementations agreed to a peak RGB distance below 0.000001 over 5,412 queries, including overlaps, no-ops and boundaries. The sample validates one small static room. An arbitrary arrangement may miss the error target. Check the recorded endpoint flags, skipped rows and overlap sample count before shipping a level.

## Correct overlapping states and intermediate poses

Enable **Fit lighting corrections** before **Bake variants** in the geometry editor. Toggle **Use corrections** after the bake to compare the same pose. **Export states** writes the companion beside the ordinary model. The fit setting belongs to this bake only. The normal field export and Send to Game transfer the ordinary model. **Blend latents** bypasses the correction. The correction needs the outputs from full endpoint fields.

Run this from a checkout with a release CLI. Choose a new output folder.

```sh
cli=.build/release/neural-light
"$cli" state-bake Examples/Shutters.nlightproject --out Calibrated --corrections
"$cli" state-decode Calibrated/States.nlight 1,0,1,0 0.7 0 1 0 1 0
"$cli" state-decode Calibrated/States.nlight 1,0,1,0 0.7 0 1 0 1 0 \
  --corrections Calibrated/States.nlrc
cc -std=c99 -O2 -I Calibrated Examples/state_decode.c -lm -o read-states
./read-states Calibrated/States.nlight 1 0 1 0 --corrections Calibrated/States.nlrc
```

The [NLRC layout](NLIGHT_FORMAT.md#optional-nlrc-v1--state-corrections) specifies the C99 and Metal calls, blending, masks and integrity checks. At this receiver the ordered result was (0.21467, 0.27349, 0.30333) with both lamps at unit gain. Applying the companion gave (0.32856, 0.36207, 0.36564). The CPU shader comparison uses all held-out positions below.

### What the independent bake learns

The original latent grids, frozen decoder and version 3 model bytes stay unchanged. The optional pass traces a midpoint for each selected variant and a simultaneous full pose for each selected pair. It subtracts the ordered decoder from the traced irradiance of each lamp. Only the training split participates, excluding every seventh receiver starting at index 3. Every correction byte is final before the extra validation poses are evaluated. Repeating the fit without the validation pass produced identical bytes.

Corrections use the dominant signed surface normal and a 4 × 4 projection of position onto the perpendicular plane. Each occupied bin stores the sum of RGB residuals divided by the sample count plus two, shrinking sparse estimates towards zero. Bins with fewer than four training receivers are discarded. The fit ranks bins by count times squared magnitude to stay within the space budget. It quantises the selected residuals with one signed 8-bit scale per row. No separate full model is trained for a combination.

For NLRC v1, the first four eligible cross-group pairs get priority, then the first four active midpoints. Rows require common lamps. Pair rows also require intersecting active cells. Total correction storage is capped at 25% of the plain base size and at 64 KiB. A row can be omitted for lack of space or signal. No correction file is written when every row is skipped. Inspect `corrections.rows` and `candidateCount` in `Report.json` to see the actual coverage. Beyond two active nonempty variants v1 falls back to the original ordering. Reordering groups requires a new fit. Parallel surfaces can share a projected bin. Abrupt changes in the dominant normal or bin can be visible.

### Fit overlapping poses together

Enable **Fit lighting corrections → Fit overlapping poses together**, then **Bake variants**. The bake traces intermediate door, shutter and screen positions together, giving extra weight to receivers whose light paths cross geometry. Leave the second option off to keep the quick independent fit. The CLI accepts one of `--joint-corrections` or `--corrections` with any single endpoint fitting option.

```sh
cli=.build/release/neural-light
scene=Examples/Screen.nlightproject
work=$(mktemp -d)
"$cli" state-bake "$scene" --out "$work/Joint" --condition-decoder --joint-corrections
"$cli" state-compare "$scene" "$work/Joint" 0.33,0.57,0,0.82 --out "$work/Pose.json"
```

The training pass samples a single variant at 25%, 50% and 75%. Pairs and triples use all combinations of 35%, 70% and 100%. `corrections.jointFitPoses` in `Report.json` counts these training poses, including any fallback to the two-group layout. A physical receiver contributes only once toward the four-receiver support threshold for a given row and bin.

For each spatial bin and lamp, a small least-squares solve estimates the RGB residuals of all selected rows together. Its coefficients follow the runtime masks and fading order. A training receiver has weight 1 + 0.5 times its blocked probe weight. The solver adds 2 to the diagonal, then reuses the original bin ranking, byte budget and signed 8-bit quantization. The field, runtime header and Metal entry points stay the same. The model and correction bytes are fixed before the withheld measurements run.

Run the [comparison](../script/compare_corrections.swift) from a source checkout after building the release CLI.

```sh
swift script/compare_corrections.swift .build/release/neural-light
```

Both fits used **Condition decoder** and the saved rays and light gains in each example. The script checks that `States.nlight` matches byte for byte. It pairs each active-region measurement with the same row, weights and receiver count. It also compares 32 additional poses per room at every held-out receiver, then measures just the subset with a blocked interpolation path. Each pose has equal weight in its column. Lower relative mean squared error is better.

| Room | Correction bytes per fit | Grid poses | Active regions, independent → joint | All receivers off grid | Blocked subset off grid |
|---|---:|---:|---:|---:|---:|
| Shutters | 2,912 | 44 | 0.004603 → 0.004487 | 0.004620 → 0.004439 | 0.010997 → 0.010093 |
| Gallery | 4,404 | 44 | 0.017936 → 0.017153 | 0.017963 → 0.016815 | 0.026724 → 0.025000 |
| Screen | 4,312 | 208 | 0.037727 → 0.037452 | 0.042071 → 0.041521 | 0.239201 → 0.223786 |
| ScreenRig | 4,312 | 208 | 0.014478 → 0.014197 | 0.010355 → 0.010043 | 0.068576 → 0.066338 |

The joint fit lowered relative error for 359 of 504 active-region checks. It raised error for 131, with 14 ties within 1e-10. Across all receivers at the 128 off-grid poses, 111 improved and 17 worsened. Check the exact target pose before choosing a fit. For example, at `1,1,0,1` in Screen, blocked-path error fell from 0.35584 to 0.34634 while the error across all receivers rose from 0.06551 to 0.06624. These are development examples, including two lighting setups of the same room. Performance on other rooms remains scene-dependent.

### Measured trade-offs

A release run on the example used 2,688 training and 448 held-out receivers. Ajar's sparse mask covered 2,676 and 443 respectively. Each correction row stored 80 bins. The five rows and header took 2,912 bytes, giving **33,765 bytes** including the 30,853-byte model. The plain base was 17,248 bytes. The same prepared field buffer is used for both blend modes. The small table is read directly.

Relative MSE compares decoded and CPU-traced linear RGB on the same held-out active receivers. For paired rows, both masks must be active. The right column counts receivers whose absolute RGB error increased.

| Weights in row order | Ordered | Corrected | Worse receivers |
|---|---:|---:|---:|
| Open + Raised (1, 0, 1, 0) | 0.013665 | 0.005404 | 144 / 448 |
| Ajar + Raised (0, 1, 1, 0) | 0.007609 | 0.004683 | 140 / 443 |
| Door at 45° (0.5, 0, 0, 0) | 0.005849 | 0.005029 | 193 / 448 |
| Door at 20° (0, 0.5, 0, 0) | 0.004940 | 0.004799 | 213 / 443 |
| Half raised (0, 0, 0.5, 0) | 0.005358 | 0.004350 | 174 / 448 |

Each pair was evaluated at the 16 combinations of 25%, 50%, 75% and 100%. Mean error fell on all 32 paired poses and the nine single intermediate poses. At 45° the blend of traced endpoint values still gave lower error (0.00161). The three single full endpoints were unchanged. **5,254 of 14,256 paired receiver observations got worse.** The largest increase in RGB distance was 0.10431. Reversing group order and rebaking changed the full Open + Raised result from 0.017967 to 0.005230. All tests use the same small room. Neither an unseen building nor animated gameplay is represented.

In the portable example, 11 measured alternating CPU passes after warm-up used 4,096 floor queries each with Open and Raised. On the development Mac the median elapsed time rose from 405 to 440 ns per receiver. These figures exclude preparation and rendering. The C99 and Metal checks covered 12,177 queries across ordered, latent and corrected modes. Peak RGB distance was below 0.000001. The C host and CLI rejected a companion from a reordered model. Keep the ordered path available for comparison.

## Three overlapping groups

In **Scene → Geometry states**, choose **Try an example → Door, shutter and sliding screen**. The example enables **Fit lighting corrections**. Click **Bake variants**. Under **Measured overlaps**, choose **Preview pose** to restore the full weights of a measured pair or triple. Toggle **Use corrections** on the same pose. The panel shows the two held-out errors and how many receivers got worse. The sliders also support intermediate poses. The panel always reports the measured full-weight pose.

[Screen.nlightproject](../Examples/Screen.nlightproject) embeds [Screen.gltf](../Examples/Screen.gltf) with [these groups](../Examples/Screen.json). The shutter can rise 25 cm or slide 55 cm. The screen moves one metre across the other side of the partition. Weights run in the order Open, Raised, Retracted, Slid. Pick only one shutter variant.

Run from a checkout after building the Release CLI. From a mounted distribution, use `cli="$PWD/Command Line/neural-light"` instead. Only the last two commands need a C compiler.

```sh
cli=.build/release/neural-light
work=$(mktemp -d "${TMPDIR:-/tmp}/screen.XXXXXXXX")
out="$work/States"
"$cli" state-bake Examples/Screen.nlightproject --out "$out" --corrections
"$cli" state-decode "$out/States.nlight" 1,1,0,1 0.7 0 1 0 1 0
"$cli" state-decode "$out/States.nlight" 1,1,0,1 0.7 0 1 0 1 0 --corrections "$out/States.nlrc"
cc -std=c99 -O2 -I "$out" Examples/state_decode.c -lm -o "$work/read"
"$work/read" "$out/States.nlight" 1 1 0 1 --corrections "$out/States.nlrc"
```

After checking shared lamps and cells, the trainer considers the first two eligible triples, four pairs and four midpoints in variant order. It shares the remaining budget across the remaining candidates, including row headers and padding. Each triple requires one extra training trace. The original model and prepared endpoint buffers stay unchanged. [NLRC v2](NLIGHT_FORMAT.md#optional-nlrc-v2--three-overlapping-groups) adds a depth split to distinguish an interior partition from a parallel outer wall. The per-lamp blend fades out a pair as the third matching group reaches full weight. Four or more active nonempty variants bypass corrections. If no triple fits, the writer retains v1.

### Measured screen example

A Release run used 32 rays per stationary receiver, six base training passes and two lamps. Of 3,136 receivers, 448 were held out throughout fitting. For each fitted triple, the CPU tracer checked all 64 combinations of 25%, 50%, 75% and 100% in the three shared masks. The values below compare relative MSE in linear RGB. Counts in the last column refer to an increase in absolute RGB error.

| Open + shutter pose + Slid | Weights | Ordered | Corrected | Worse receivers |
|---|---|---:|---:|---:|
| Raised | All 100% | 0.503008 | 0.089156 | 69 / 317 |
| Raised | All 50% | 0.111024 | 0.094273 | 126 / 317 |
| Retracted | All 100% | 0.039979 | 0.019710 | 68 / 320 |
| Retracted | All 50% | 0.019819 | 0.016238 | 123 / 320 |

The mean of the 128 pose errors fell from 0.090670 to 0.046946. All poses improved in aggregate. **14,886 of 40,768 individual observations worsened**, with a maximum increase of 0.79776 in RGB distance. The same budget without the depth split gave 0.047082 and improved 125 poses. These are development measurements on one synthetic room.

The 17,248-byte plain base grew to 34,156 bytes for the four variants. The companion used 4,312 bytes, bringing the total to 38,468 bytes. Ten of eleven eligible rows fit, each with 58 bins. The host also allocates 86,240 bytes for the prepared fields. Read `corrections.rows` for the selected tuples and `corrections.checks` for all 208 midpoint, pair and triple comparisons. Only triples include `third` and `thirdWeight` in a check.

The corrected overlap study leaves individual endpoints unchanged. On the full bounding box, Open, Retracted and Slid met the proposed 1.1× target. **Raised alone missed**, with 0.026539 versus 0.013666 for its own separate bake. The CLI and editor flag this result. Keep the ordinary comparison and inspect your level before using the sidecar. Training results can vary between Debug and Release. Pair a companion only with its exact field.

One Release CLI bake including all comparisons took 4.24 s and reached 12,419,072 bytes of resident memory on the development Mac. Decode agreement between C99 and Metal peaked at 0.000000718 RGB distance across 13,530 screen queries, including ordinary, latent and corrected output. The standalone C99 example also matched the CLI within 0.00001 per channel on seven floor queries, including fractional weights. An AddressSanitizer and UndefinedBehaviorSanitizer build completed those queries and rejected simultaneous Raised and Retracted weights. Each build configuration reproduced its own field and companion byte for byte. The original Shutters example retained its existing Release v1 bytes.
