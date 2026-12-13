# Explicit lights and layer names

A project starts with the built-in ring: one lamp per layer, alternating warm and cool. Import point lights to bake a real rig. Name the layers so a host can show them. Split a layer when lights that shared one gain need separate control.

## Import point lights

1. Open a project and choose **Scene**.
2. Choose **Import Lights…** and select an embedded glTF 2.0 file with `KHR_lights_punctual`. [Lights.gltf](../Examples/Lights.gltf) fits the two-metre sample room.
3. Each placed point light becomes one layer, in scene order. With more than 32 lights the importer fills 32 layers with contiguous groups.
4. Train again. The layer count slider is fixed while explicit lights are present. **Use Built-in Lamps** restores the ring. Undo reverses each step.

```sh
swift build -j 2
cli="$(swift build --show-bin-path)/neural-light"
mkdir -p build/lights
"$cli" lights Examples/Sample.nlightproject --from Examples/Lights.gltf \
  --out build/lights/Rig.nlightproject --layers 2
"$cli" lights build/lights/Rig.nlightproject
```

The second command lists every layer with its ID, name, gain and light indices. `--layers` chooses 1…32 contiguous groups and cannot exceed the number of lights. `lights <project> --clear --out <new-project>` removes the rig.

The importer reads node transforms in world metres. Spot lights, directional lights, dark lights and lights outside the default scene are left out and listed under `skipped`. A light used by several nodes is imported once per node, with a numbered name. The file needs no meshes. Lights must lie within 16 scene extents of the geometry.

Light strength is relative. The importer multiplies each colour by its intensity divided by the largest intensity in the file. Both tracers then use the same falloff as the built-in lamps, 0.34 / (0.08 + d²) with d in bake-cube units. A rig that repeats the built-in positions and tints reproduces the built-in bake. Candela values are not converted to scene radiance. Use the layer gains and exposure to set the level.

A project with explicit lights stores them under `lights` and uses project version 4, so an older editor reports an unsupported version and cannot bake the ring by mistake. Each entry has a unique `name` of 1…63 UTF-8 bytes, `positionMeters`, a linear `color` from 0 to 1,000 and a zero-based `layer`. Use 1…256 lights. Every layer needs at least one light. The door study, door bake and layer study use the built-in ring and reject explicit lights. Geometry states bake with either.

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

`--lights` takes zero-based light indices from the listing. Choose some, but not all, of the lights in the layer. A field holds at most 32 layers. The built-in ring already has one lamp per layer and cannot be split. There is no merge command. Use undo, or import the rig again with a smaller `--layers` value.

Each of these commands writes a new project. When the input keeps [project history](STUDIO_PROJECT.md), the output records the edit and `history undo` reverses it.

## Names beside an exported field

The NLGT file stores no strings and is unchanged by names. When a project has custom names or explicit lights, **Export**, `export` and `train` also write `<field name>.nlightnames` next to the field. Readers of NLGT v1, v2 and v3 need no change and may ignore the sidecar. A lighting states folder gains `States.nlightnames` in the same case. A project with default names and the built-in ring writes no sidecar. Write one on its own with `names <project> --out <file.nlightnames>` and print it with `inspect <file.nlightnames>`.

```json
{
  "format": "neurallight.names",
  "layers": {
    "lamp0": { "lights": ["Desk lamp"], "name": "Desk lamp" },
    "lamp1": { "lights": ["Corner"], "name": "Back wall" },
    "lamp2": { "lights": ["Window"], "name": "Window" }
  },
  "schemaVersion": 1
}
```

Use UTF-8 JSON of at most 1 MiB. `layers` lists every layer from `lamp0` without gaps, 1…32 entries. Each `name` is unique. `lights` is present for explicit rigs and lists the light names mixed by that layer. In Swift, read it with `try LightNames(data)` and call `try names.validate(layerCount:)` with the layer count of the loaded field before showing the names. A C host reads the JSON with its own parser and makes the same count check. [Studio Link](STUDIOLINK.md) 1.0 sends the field and curve files. Copy the names file separately.

## Checks

Run `swift test -j 2 --skip Metal` for the [CPU checks](../Tests/KitTests/SceneLightTests.swift). They compare an explicit copy of the ring with the built-in lamps, check that grouped layers equal the sum of their lights and that a split keeps the mix, and exercise import, naming, the sidecar and command-line undo. Two further tests in that file need a GPU. They compare the Metal sampler with the CPU tracer on an explicit rig and check the sidecar written by a full export.
