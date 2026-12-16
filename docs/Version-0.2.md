# Neural Light Studio 0.2 plan

**Proposed work.** The commands, formats and acceptance targets below describe future changes. The [roadmap](Roadmap.md) and [engine guide](Engine.md) describe the starting point. Keep the native macOS 27 SwiftUI app and `neural-light` on one offline StudioKit implementation. Resolve each prerequisite before starting its dependent feature. P0 covers the core workflow, followed by P1 integration and any P2 calibration.

## Animate lights and preview geometry states

The [current field](Engine.md) uses three quantised grids and a 39 → 32 → 32 → 3L decoder. `Scene.swift` supplies static geometry and up to 32 emitters. The [field reader](NLIGHT_FORMAT.md) supports v1 and v2. Per-layer gains already change the mix. Changes to visibility require an additional representation.

### 0.2-P0-1 · Independent layers and failure curves

**Implemented subset.** The sampler, trainer, comparisons and both decoders accept 32 layers. The [layer study](Engine.md) uses the same traced samples at three layer counts. The [gain sidecar](Curves.md) supports all five curve types and an undoable preview. The built-in layout assigns one light per indexed layer. [Explicit point, spot and directional lights](Lights.md) can be imported from `KHR_lights_punctual`, grouped into layers and baked by both tracers. Spot cones use the extension's falloff and directional lights have no distance term. Layers take custom names, saved in the project and written to a `.nlightnames` sidecar beside the unchanged field. Undoable commands split a layer that holds several lights and merge two layers while keeping the mix. The [measured CPU and Metal checks](Lights.md#measured-sampler-agreement) passed for point, spot and directional lights, with a peak channel difference below 0.000002. The sidecar export test also passed. The state directory that this plan once listed as a future revision beyond NLGT v2 is [NLGT 3](NLIGHT_FORMAT.md#nlgt-v3--independent-geometry-states), described under 0.2-P0-2. Files without geometry states are still written as version 1 or 2, and readers of those versions reject version 3.

- Require identical gain values in Swift and C for fixed time and seed, including key boundaries. At 32 layers require the mixed result to equal the ordered weighted sum of individual decodes using the same accumulation order.
- Compare held-out errors with 32 individual and eight merged layers on the same scene. Record per-layer and summed errors without assuming an accuracy benefit. At 8, 16 and 32 layers measure CPU time per million points and GPU time per rendered frame independently.

### 0.2-P0-2 · Door and shutter variants

**Source preview available.** The [geometry state editor](GeometryStates.md) and CLI support independently posed glTF groups, ordered overlap and [NLGT 3 files](NLIGHT_FORMAT.md). The two-group fixture passes the proposed full-box endpoint target. Its optional [training-only correction pass](GeometryStates.md#correct-overlapping-states-and-intermediate-poses) adds 2,912 bytes. The original [single-door trial](CPUReference.md#export-a-hinged-door) still exports the NLP1 sidecar.

**Three-group study.** [NLRC v2](GeometryStates.md#three-overlapping-groups) adds up to two fitted triples and preserves v1 for scenes with no fitted triple. In the screen fixture all 128 tested triple poses showed lower aggregate error, with some receivers worse. The raised shutter alone misses the proposed full-box target. Four active groups use the original ordered blend. Validation in production levels remains open.

**Optional endpoint refinement.** The [linear-RGB pass](GeometryStates.md#optional-endpoint-refinement) adjusted existing latent values without enlarging any of the tested patches. Ten of 11 nonempty endpoints across the three projects met the proposed target. Screen’s raised shutter remained above it, with a ratio of 1.712. Three intermediate poses on the four-light rig had higher aggregate error.

The optional [balance pass](GeometryStates.md#balance-endpoints) reduced Screen’s raised-shutter ratio to 1.420 without enlarging its field or corrections.

**Joint training.** [Condition decoder](GeometryStates.md#condition-decoder) reduced that ratio to 0.925. All four base poses and 14 active endpoints in Screen, ScreenRig, Shutters and Gallery met the 1.1× target. Two single-variant comparisons and 19 corrected poses got worse. The standard bake stays the default. Production-level evaluation remains open.

1. In Scene, group nodes into at least two named variants. Bake the first variant of every group as the base. Trace each alternative independently, avoiding a bake for every combination. Select regions with a local irradiance change over 2%, define the near-black tolerance and align boxes to the grid.
2. Within each box fit latent grids with frozen decoder weights. Specify the group and variant names, grid bounds, layer mask, offsets, sizes and per-channel scale and bias. Limit the initial file to 64 patches. Document and test a fixed overlap order and point-in-box convention in C and Metal. Reject malformed or overlapping byte ranges.
3. Decode base and patched values and blend outputs by host-supplied weight. Offer a preview slider and a faster experimental single decode using blended latents. Compare the two methods at equal sample positions. The scope covers discrete variants only.

At each endpoint require held-out error in the box at most 1.1× a dedicated bake for that state. Outside all boxes require bytes identical to the base. At intermediate angles compare each approximation and a linear blend of traced endpoints to the independently traced geometry. Record overlap error, patch bytes versus a second whole model and time per method. Require peak RGB distance below 0.0001 between C and Metal, matching the current parity test. Include two overlapping groups and a no-change group that emits zero patches and reports why.

## Shared suite work

Transport, benchmark and history code comes from the local `studio-suite` project. This tool includes its own copies and builds independently.

### 0.2-S1 · Local live link

**Available in the source preview.** [Studio Link 1.0](STUDIOLINK.md) supports `.nlight` fields and `.nlightcurves` sidecars. Use the toolbar, the 500 ms send-on-save option or `neural-light link send`. [Pinned files](../script/studio-link-1.0.sha256) cover the Swift sender, editor integration, C99 receiver and checks. Validate the layer names against the active field before accepting a gain curve. The door patch format is separate.

The shared test host saw 1,000 ordered tickets from two senders. A separate test exercised 1,000 process exits at 28 points in publication, including incomplete temporary writes. No committed payload was missing or had an incorrect CRC. The 60 Hz polling test measured about 9 ms median and 20 ms maximum from the start of the marker rename to a returned ticket on this Mac. This excludes export and any subsequent host work. No allocator callbacks or direct header allocations were detected after opening. System library internals were outside the measurement.

### 0.2-S2 · Benchmark history

**Shared benchmark preview.** The [local benchmark guide](Benchmarks.md) lists the implemented metrics and the remaining noise limitations. Each CLI can generate a combined offline board. Additional metrics and long-duration gates remain proposed.

Add `neural-light bench [--gate cpu|gpu|long] [--out file]`. Record held-out RGB error, leakage and byte-matched probe comparisons from `Compare.swift`, layer accuracy, patch size and overlap error, CPU throughput and GPU frame cost. Document stable metric IDs in the README. Append one `studio.bench` schema 1 JSON record per metric to ignored `.bench/history.jsonl` with tool version, commit or `unknown`, dirty flag, UTC date, machine model, chip, memory, OS, gate, metric, value, unit, better direction, item, threshold and seed.

The standalone `studio-bench` command emits deterministic Markdown and standalone HTML with inline SVG trends, latest values, bounds and status. Separate machines and gates. Use the previous five clean runs per metric, median baseline and noise equal to 1.4826 times median absolute deviation with a floor of 1% of the baseline magnitude. Flag a worsening beyond three noise units, any threshold breach or any exact hash change. Show insufficient history explicitly. Let `--fail-on-regression` return a failing status.

Check every injected shift of at least four noise units on seeded histories. Target fewer than 1% false alarms across 100 noise-only series of 50 runs. Report misses and false alarms before adopting the rule. Test machine isolation, a single changed hash, absent metrics and renames via an alias map and byte-identical board regeneration.

### 0.2-S3 · Project history

**Available in the source preview.** The [portable project format](STUDIO_PROJECT.md) stores an optional versioned history block in each `.nlightproject` document. The window’s undo manager and `neural-light history` operate on the same saved cursor. The first edit offers to keep history. File links use relative paths and SHA-256 checks. Editing after undo discards the redo branch.

Change a layer, a light setting or a training parameter. The separate lighting atlas and door correction files keep their own versions.

The local history covers edits that change the document. A separate CLI export or training run is independent. Record an external model or dataset explicitly with a file or manifest reference. Updating a reference is an undoable action. The linked asset stays intact.

## Migration and release evidence

The history schema has its own version. Existing readers still see their usual fields and tool format version. Test each reader against the included plain sample and an upgraded copy. Older writers can drop unknown fields on save. To keep the original project, use `history extract --original` with a fresh output path. For an inspection folder, use `history unpack`.

Run `./script/test_history.sh` for CLI checks or pass both the new and old executable paths to compare readers. Run `STUDIO_HISTORY_LONG=1 swift test -c release --filter projectHistoryReplay` for 1,000 sequences of 50 edits. Each sequence checks intermediate payloads through undo, redo and reopening. The short suite checks corruption, partial journal recovery, pruning and unchanged source files after failed edits. The shared sources and tests are pinned in `script/studio-project-1.0.sha256`.

Run the [release checks](Release.md), app and CLI fixtures, portable runtime tests and applicable hardware gates. Publish measured comparisons including failed targets, skipped gates and exact blockers. Keep the simpler reference as default when an approximation loses. List the pinned suite revision and observed feature status alongside the benchmark results. For comparisons needing an empirical limit, measure first and then allow 20% deterioration in the relevant direction. Keep hardware observations specific to the machine tested.
