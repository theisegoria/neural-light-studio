# Bake a door and a shutter in the same room

Open [Shutters.nlightproject](../Examples/Shutters.nlightproject). In **Scene**, choose **Geometry states** (⇧⌘G), then **Bake variants**. From an empty document choose **Try door and shutter** first. Drag Open or Ajar to swing the door. Drag Raised to move the shutter independently. Unchanged deliberately has no effect. The right pane previews receiver lighting and shows the size of each patch. The moving meshes use a neutral material preview.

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

## Author a group

Use an embedded glTF with at least two mesh nodes. Select one or more mesh nodes per group and leave at least one stationary receiver. The original pose is the base for each group. The [editable group list](../Examples/Shutters.json) uses node indices from the glTF. A positive yaw applies a right-handed rotation about world Y at the specified pivot. Translation follows rotation. Pivots and offsets use metres. A weight of 0.5 previews half of the rotation and translation. Move groups earlier or later to set the order for overlapping lamps. A later replacement at full weight takes precedence.

Names fit 31 UTF-8 bytes. A file supports up to 64 non-base variants in total. Pass an empty JSON array to `states` to clear the groups. Ordinary projects keep their v1 or v2 format. Grouped projects and runtime fields require v3 readers. Project history is optional.

## How to read Report.json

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
