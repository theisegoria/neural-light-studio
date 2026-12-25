# Explicit lights and layer names

A project starts with the built-in ring: one lamp per layer, alternating warm and cool. Import point, spot and directional lights to bake a real rig. Name the layers so a host can show them. Split a layer when lights that shared one gain need separate control, and merge two layers that should share one.

## Import lights

1. Open a project and choose **Scene**.
2. Choose **Import Lights…** and select an embedded glTF 2.0 file with `KHR_lights_punctual`. [Lights.gltf](../Examples/Lights.gltf) fits the two-metre sample room.
3. Each placed light becomes one layer, in scene order. With more than 32 lights the importer fills 32 layers with contiguous groups.
4. Train again. The layer count slider is fixed while explicit lights are present. **Use Built-in Lamps** restores the ring. Undo reverses each step.

```sh
swift build -j 2
cli="$(swift build --show-bin-path)/neural-light"
mkdir -p build/lights
"$cli" lights Examples/Sample.nlightproject --from Examples/Lights.gltf \
  --out build/lights/Rig.nlightproject --layers 2
"$cli" lights build/lights/Rig.nlightproject
```

The second command lists every layer with its ID, name, gain and light indices, then every light. `--layers` chooses 1…32 contiguous groups and cannot exceed the number of lights. `lights <project> --clear --out <new-project>` removes the rig. The example has three point lights and one spot light, so two layers hold two lights each.

The importer reads node transforms in world metres. Dark lights, lights outside the default scene and light types other than point, spot and directional are left out and listed under `skipped`. A light used by several nodes is imported once per node, with a numbered name. The file needs no meshes. Point and spot lights must lie within 16 scene extents of the geometry.

### Point, spot and directional lights

| Type | What is stored | Falloff in both tracers |
| --- | --- | --- |
| Point | Position | 0.34 / (0.08 + d²), the built-in lamp falloff, with d in bake-cube units |
| Spot | Position, direction, inner and outer cone angle | The point falloff times the cone term below |
| Directional | Direction | 0.34, with no distance term |

A spot or directional light points along its node's local −Z axis, as `KHR_lights_punctual` defines. The importer stores that axis as a unit vector in world space. A node scaled to zero along Z has no direction and is an error.

The cone follows the extension. Angles are in radians from the axis. A missing `innerConeAngle` is 0 and a missing `outerConeAngle` is π/4. The importer requires 0 ≤ inner < outer ≤ π/2. With c the cosine of the angle between the axis and the ray from the light to the surface:

```text
scale  = 1 / max(0.001, cos(inner) − cos(outer))
offset = −cos(outer) × scale
cone   = clamp(c × scale + offset, 0, 1)²
```

The light is at full strength inside the inner cone and dark outside the outer cone. Swift computes scale and offset once in single precision and passes the same two numbers to the C++ reference and the Metal sampler.

A directional light has no position. Every surface point sees it from the same direction, and the shadow ray runs 10 bake-cube units, which is past any geometry. Its strength equals a point light of the same colour about 0.96 bake-cube units away. The saved position of a directional light is ignored.

Light strength is relative. Point and spot intensities are in candela and directional intensities are in lux, so the two cannot be compared. The importer multiplies each point and spot colour by its intensity divided by the largest point or spot intensity in the file. Directional lights are scaled the same way among themselves. A rig that repeats the built-in positions and tints reproduces the built-in bake. Neither unit is converted to scene radiance. Use the layer gains and exposure to set the level.

### In the project file

A project with explicit lights stores them under `lights`. Each entry has a unique `name` of 1…63 UTF-8 bytes, `positionMeters`, a linear `color` from 0 to 1,000 and a zero-based `layer`. Use 1…256 lights. Every layer needs at least one light. A spot light adds `"kind": "spot"`, a unit `direction`, `innerConeAngle` and `outerConeAngle`. A directional light adds `"kind": "directional"` and a unit `direction`. A point light has none of these keys.

| Rig | Project version | Who can open it |
| --- | ---: | --- |
| Point lights only | 4 | This editor and the one that introduced explicit lights. The saved bytes are the same in both. |
| Any spot or directional light | 5 | This editor. An editor that knows only point lights reports an unsupported version, so it cannot bake a spot light as a point light. |

Editors older than version 4 reject both, so none can bake the ring by mistake. The exported field is unchanged by the light type. It keeps the [NLGT version](NLIGHT_FORMAT.md) for its layer count. The door study, door bake and layer study use the built-in ring and reject explicit lights. Geometry states bake with either.

## Name a layer

In any workspace with **Light layers**, choose the pencil beside a gain, enter a name and choose **Rename**. **Use Default Name** clears it. A layer with one explicit light shows that light's name until you choose another. Other layers show Lamp 1 to Lamp 32.

```sh
"$cli" layer-name build/lights/Rig.nlightproject lamp1 "Back wall" \
  --out build/lights/Named.nlightproject
```

Names are 1…63 UTF-8 bytes without control characters and must differ between layers. The project stores them under `layerNames`, keyed by layer ID. The project version is unchanged, so older editors open the file and ignore the names. Saving there drops them. Reducing the layer count discards the names of removed layers. Renaming does not start a new bake.

Layer IDs remain `lamp0` to `lamp31` in [curve files](Curves.md), gains and commands. A name is a label and never replaces the ID.

## Split a layer

A layer with several lights has one gain. In **Scene**, open **Split** for that layer and choose a light. The light moves to a new last layer. Existing IDs keep their meaning. The new layer starts at the source layer's gain, so the mixed result is unchanged until you move either slider. Undo restores the previous layers, names and gains. Train again to bake the extra layer.

```sh
"$cli" layer-split build/lights/Named.nlightproject lamp0 --lights 1 \
  --out build/lights/Split.nlightproject --name "Window"
```

`--lights` takes zero-based light indices from the listing. Choose some, but not all, of the lights in the layer. A field holds at most 32 layers. The built-in ring already has one lamp per layer and cannot be split.

## Merge two layers

Merging is the inverse of a split. In **Scene**, open **Merge … into…** for the layer to remove and choose the layer that receives its lights. Undo restores the previous layers, names, gains and light colours. Train again to bake the result.

```sh
"$cli" layer-merge build/lights/Split.nlightproject lamp0 --from lamp2 \
  --out build/lights/Merged.nlightproject
cmp build/lights/Named.nlightproject build/lights/Merged.nlightproject
```

The first ID is the layer that stays. `--from` names the layer that is removed. Add `--name <name>` to name the merged layer. Here the split is undone, so the result is byte-identical to the project that was split.

**IDs.** The removed layer leaves no gap. Every later layer moves down by one ID and keeps its gain and its custom name. A custom name on the removed layer is dropped. [Curve files](Curves.md) address layers by ID, so update a curve file that names the removed layer or a later one.

**Gains.** A merged layer has one gain, and the mix stays the same in every case that is allowed:

| Gains of the two layers | Merged gain | Light colours |
| --- | --- | --- |
| Equal | That gain | Unchanged |
| Different, both above 0 | The larger gain | Lights from the quieter layer are multiplied by smaller ÷ larger |
| One at 0, the other above 0 | Refused | Unchanged |

With different gains the ratio moves into the stored colours of the quieter lights. For example, layers at 1.5 and 0.5 merge to gain 1.5, and the lights that were at 0.5 keep one third of their colour. A layer at gain 0 would store dark lights, which a project cannot hold. Raise its gain, or set both layers to the same gain, then merge. Gains are compared as the single-precision values the mix uses.

A layer without a moved slider takes its default from the warm or cool control by position. When such a layer moves down, the merge writes its gain into the project so the value does not change. The built-in ring has no stored lights and cannot be merged. Lower the layer count instead.

Each of these commands writes a new project. For input with [project history](STUDIO_PROJECT.md), choose a new name in the same folder so links in undo and redo steps still resolve. Use `history undo` to reverse an edit. If the project is unchanged, the copy keeps any pending redo steps.

## Names beside an exported field

The editor and CLI briefly lock the destination folder while publishing the field and its names. If another process holds that lock, retry the export when it finishes. Field export checks the neighboring names file before baking and again after staging the field, including when you return to the default lamps. Two rigs with the same layer count can have different names or light assignments. An identical, unlinked names file can stay in place. If another file, link or folder occupies that path, choose another field name or move the previous export and its names file together. A conflict detected during the bake leaves the previous field and the competing names file unchanged.

The NLGT file stores no strings and is unchanged by names. When a project has custom names or explicit lights, **Export**, `export` and `train` also write `<field name>.nlightnames` next to the field. Readers of NLGT v1, v2 and v3 need no change and may ignore the sidecar. A lighting states folder gains `States.nlightnames` in the same case. A project with default names and the built-in ring writes no sidecar. Write one on its own with `names <project> --out <file.nlightnames>` and print it with `inspect <file.nlightnames>`.

Choose a new field name or an existing regular file without links. The editor and CLI recheck the field before publishing the bake. If another export finished first, or someone edited or removed the field during baking, check that destination before trying again. A matching names file can be reused. Choose a different field name if the labels differ.

```json
{
  "format": "neurallight.names",
  "layers": {
    "lamp0": { "lights": ["Desk lamp"], "name": "Desk lamp" },
    "lamp1": { "lights": ["Corner", "Stage"], "name": "Back wall" },
    "lamp2": { "lights": ["Window"], "name": "Window" }
  },
  "schemaVersion": 1
}
```

Use UTF-8 JSON of at most 1 MiB. `layers` lists every layer from `lamp0` without gaps, 1…32 entries. Each `name` is unique. `lights` is present for explicit rigs and lists the light names mixed by that layer. In Swift, read it with `try LightNames(data)` and call `try names.validate(layerCount:)` with the layer count of the loaded field before showing the names. A C host reads the JSON with its own parser and makes the same count check. [Studio Link](STUDIOLINK.md) 1.0 sends the field and curve files. Copy the names file separately.

## Checks

Run `swift test -j 2 --skip Metal` for the [CPU checks](../Tests/KitTests/SceneLightTests.swift). They cover these cases on the CPU tracer:

- An explicit copy of the ring matches the built-in lamps. Grouped layers equal the sum of their lights, for every light type.
- Six spot cones of half-angle π/2 along ±X, ±Y and ±Z from one position add up to the point light there. This holds only for the squared cone term above.
- A directional light matches a point light 2,000 bake-cube units away along the same direction, with its colour scaled by the point falloff.
- A split keeps the mix. A merge keeps the mix with equal and with different gains, and merging a split layer back restores the project bytes.
- Import, naming, the sidecar, project versions 4 and 5 and command-line undo.

Three further tests in that file need a GPU. `spotAndDirectionalLightsMatchOnCPUAndMetal` compares the Metal sampler with the CPU tracer on a rig with all three light types, per layer and per light, to a peak difference below 0.0001. `explicitLightsMatchOnCPUAndMetal` does the same for point lights. `exportWritesLayerNamesBesideTheFieldOnMetal` checks the sidecar written by a full export.

### Measured sampler agreement

The 14 December 2026 run of the `NeuralLightStudioTests` scheme passed all 98 tests on Apple silicon with macOS 27.2.1, using the Debug configuration. The sample room used 16 rays per query. The mixed rig sampled every 23rd surface patch. The seven point lights used the first 128 patches.

| Rig | Compared results | Peak absolute channel difference |
| --- | --- | ---: |
| Point, spot and directional, three layers | CPU and Metal | 1.4305115 × 10⁻⁶ |
| Same rig, one layer per light | CPU and Metal | 1.4603138 × 10⁻⁶ |
| Seven point lights, three layers | CPU and Metal | 4.172325 × 10⁻⁷ |
| Seven point lights, one layer per light | Built-in and explicit rings on Metal | 1.1920929 × 10⁻⁷ |

In the export check, renaming the second layer to “Window” kept the field bytes identical. The sidecar contained both names and its layer count matched the decoded field. These measurements cover the sampler and file export. They do not measure a camera capture or the visual quality of a trained reconstruction.

Run the three checks independently with `swift test -j 2 --filter 'spotAndDirectionalLightsMatchOnCPUAndMetal|explicitLightsMatchOnCPUAndMetal|exportWritesLayerNamesBesideTheFieldOnMetal'`.
