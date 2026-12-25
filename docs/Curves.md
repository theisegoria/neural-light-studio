# Light curves

Each `.nlightcurves` file animates the mix of an existing lighting field. Adjusting gains leaves the baked weights, scene and geometry intact.

## Preview a failure

1. Open the two-layer sample in Neural Light Studio.
2. In **Compare**, choose **Load Curves** and select [Failure.nlightcurves](../Examples/Failure.nlightcurves).
3. Scrub **Curve time**. The first lamp sputters for two seconds. At two seconds both lamps are dark. The second lamp then rises linearly to 1.25 at four seconds.
4. Choose **Apply Gains** to use those absolute values in the comparison. Undo restores the previous mix. Saving the project preserves the sampled mix. Keep the sidecar separately to replay it later.

For a command-line check, sample the restoration halfway through. The output project should contain `lamp0` at zero and `lamp1` at 0.625.

```sh
swift build -j 2
cli="$(swift build --show-bin-path)/neural-light"
mkdir -p build/curves
"$cli" curves Examples/Sample.nlightproject Examples/Failure.nlightcurves \
  --time 3 --out build/curves/Recovered.nlightproject
"$cli" inspect build/curves/Recovered.nlightproject
```

Choose a new output file. If the source has saved history, keep the copy in the same folder so links still resolve. A changed mix records **Apply gains** as one undoable step. Undo restores the previous mix without needing the curves file. An unchanged mix keeps any pending redo steps.

## Schema 1

Use UTF-8 JSON. The writer sorts object keys. Each layer ID matches the project control, from `lamp0` for the first lamp to `lamp31` for the thirty-second. A two-layer project accepts only `lamp0` and `lamp1`. [Custom layer names](Lights.md#name-a-layer) are labels only. Curves always use the IDs. Unknown IDs cause the entire operation to fail and the error names the missing layer. Unlisted layers keep their previous gains.

```json
{
  "format": "neurallight.curves",
  "layers": {
    "lamp0": { "gain": 1.25, "kind": "steady" },
    "lamp1": { "depth": 0.5, "gain": 2, "kind": "flicker", "rate": 13, "seed": 9 },
    "lamp2": { "duration": 2, "kind": "fail", "seed": 42 },
    "lamp3": { "duration": 1.5, "gain": 2, "kind": "restore", "start": 2 },
    "lamp4": { "keys": [[0.5, 0], [1, 3], [2, 0.5]], "kind": "scripted" }
  },
  "schemaVersion": 1
}
```

This example requires at least five layers. All times use seconds. A curve's local time is the greater of zero and the supplied time minus `start` (default 0). Sampling before the start holds the initial value. The optional `gain` defaults to 1 and must fall in 0…3. Curve samples replace prior values, so seeking back and applying the same time twice gives the same result.

| Kind | C ID | Behavior |
| --- | --- | --- |
| `steady` | 0 | Constant gain |
| `flicker` | 1 | Deterministic gain variation at a fixed rate |
| `fail` | 2 | Flicker until `duration`, then exactly zero |
| `restore` | 3 | Linear ramp from zero to gain over `duration`, then hold |
| `scripted` | 4 | Linear interpolation between `[seconds, absoluteGain]` pairs, holding the outer values beyond the first and last keys |

Flicker and failure use `rate` in samples per second (default 12, greater than zero and at most 1,000), `depth` in 0…1 (default 0.75) and a UInt32 `seed` (default 0). The C evaluator hashes each integer time bucket and seed, so seeking requires no accumulated random state. A depth of zero holds the base gain during the flickering phase.

Failure and restoration require a positive `duration`. Scripted curves require 1…4,096 strictly increasing keys and omit `gain`. The loader accepts 1…32 layers and at most 4 MiB per file. Start and key times are in 0…86,400 seconds. Duration is at most 86,400 seconds. Sampling time can reach 172,800 seconds to include the final key after a delayed start.

## Swift and C

For one sample, call `try Engine.applyCurves(data, to: project, at: seconds)`. For repeated sampling, parse once with `let curves = try LightCurves(data)`. Use `try curves.values(for: project, at: seconds)` for the named gains or `try curves.applying(to: project, at: seconds)` for a new project. Write canonical JSON with `try curves.encoded()`.

The Swift implementation calls [nl_gain](../Runtime/nlight_decoder.h) directly. Supply Float32 local time, the numeric kind above and the same defaults in a C host. For scripted curves, pass interleaved Float32 time and gain values and the number of pairs. The host validates IDs, lengths and order before evaluation.

Run `swift test -j 2` for [sidecar checks](../Tests/KitTests/CurveTests.swift). They compare C and Swift gains at key boundaries and between keys, sample the failure fixture, check idempotent application and reject malformed curves.
