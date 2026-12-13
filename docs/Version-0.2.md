# Neural Light Studio 0.2 plan

**Proposed work.** The commands, formats and acceptance targets below describe future changes. The [roadmap](Roadmap.md) and [engine guide](Engine.md) describe the starting point. Keep the native macOS 27 SwiftUI app and `neural-light` on one offline StudioKit implementation. Resolve each prerequisite before starting its dependent feature. P0 covers the core workflow, followed by P1 integration and any P2 calibration.

## Animate lights and preview geometry states

The [current field](Engine.md) uses three quantised grids and a 39 → 32 → 32 → 3L decoder. `Scene.swift` supplies static geometry and up to 32 emitters. The [field reader](NLIGHT_FORMAT.md) supports v1 and v2. Per-layer gains already change the mix. Changes to visibility require an additional representation.

### 0.2-P0-1 · Independent layers and failure curves

**Implemented subset.** The sampler, trainer, comparisons and both decoders accept 32 layers. The [layer study](Engine.md) uses the same traced samples at three layer counts. The [gain sidecar](Curves.md) supports all five curve types and an undoable preview. The current procedural layout assigns one light per indexed layer. Importing explicit scene lights, custom names and a group splitting command remain open. Future state directories require a revision beyond NLGT v2.

- Require identical gain values in Swift and C for fixed time and seed, including key boundaries. At 32 layers require the mixed result to equal the ordered weighted sum of individual decodes using the same accumulation order.
- Compare held-out errors with 32 individual and eight merged layers on the same scene. Record per-layer and summed errors without assuming an accuracy benefit. At 8, 16 and 32 layers measure CPU time per million points and GPU time per rendered frame independently.

### 0.2-P0-2 · Door and shutter variants

**Single-door preview available.** The [Door workspace and CLI](CPUReference.md#export-a-hinged-door) fit sparse replacement latents with a frozen decoder and compare two runtime blends with independently traced poses. The [NLP1 sidecar](NLIGHT_FORMAT.md#nlp1-hinged-door-sidecar) supports one procedural group and a finest-cell mask. The sample meets the endpoint target with twice as many grid-only epochs as full-field epochs. Imported glTF variants, multiple groups, overlap evaluation and a general state directory remain open. The checklist below describes the wider target.

1. In Scene, group nodes into at least two named variants. Bake the first variant of every group as the base. Trace each alternative independently, avoiding a bake for every combination. Select regions with a local irradiance change over 2%, define the near-black tolerance and align boxes to the grid.
2. Within each box fit latent grids with frozen decoder weights. Specify the group and variant names, grid bounds, layer mask, offsets, sizes and per-channel scale and bias. Limit the initial file to 64 patches. Document and test a fixed overlap order and point-in-box convention in C and Metal. Reject malformed or overlapping byte ranges.
3. Decode base and patched values and blend outputs by host-supplied weight. Offer a preview slider and a faster experimental single decode using blended latents. Compare the two methods at equal sample positions. The scope covers discrete variants only.

At each endpoint require held-out error in the box at most 1.1× a dedicated bake for that state. Outside all boxes require bytes identical to the base. At intermediate angles compare each approximation and a linear blend of traced endpoints to the independently traced geometry. Record overlap error, patch bytes versus a second whole model and time per method. Require peak RGB distance below 0.0001 between C and Metal, matching the current parity test. Include two overlapping groups and a no-change group that emits zero patches and reports why.

## Shared suite work

Define the three contracts first in a proposed `studio-suite` package with a C99 header, Swift utilities and conformance vectors. Pin each imported file by version and SHA-256. Test the vendored vectors here so this project can build independently. The work below is part of this tool’s 0.2 scope.

### 0.2-S1 · Local live link

Send `nlight` and `nlightcurves` for `.nlight` fields and `.nlightcurves` as presentation data. Verify layer identities against the active field before accepting a curve change. Add **Send to Game**, a channel picker, the last acknowledgement and optional send-on-save with a 500 ms debounce. Expose `neural-light link send <asset> --channel <name>`. Use a watched `StudioLink/<channel>` folder in per-user Application Support, with no network or socket. Aim for a visible change within one second.

Specify `STUDIOLINK.md`. Flush and atomically rename the staged asset before publishing its ticket the same way. Use sorted JSON `studiolink.ticket` schema 1 with sender identity, monotonically increasing 64-bit `seq`, tool and version, `assetKind`, stable `assetId`, relative path, byte count, CRC32, format version and authority. Retain at most 32 tickets per asset, removing only sender-owned data. The single-threaded `studiolink.h` receiver has no global state and exposes `sl_open`, `sl_poll` and `sl_ack`. The host validates the asset, chooses a frame boundary and returns applied or rejected with a reason. Only the authoritative host may accept simulation changes.

Test 1,000 tickets across two senders in per-sender order and 1,000 interrupted writes with zero incomplete published assets. Require rejection acknowledgements for CRC and version errors, bounded offline retention and no allocations after warm-up. Measure rename-to-poll latency at 60 Hz against a 100 ms target and report idle polling cost.

### 0.2-S2 · Benchmark history

**Shared benchmark preview.** The [local benchmark guide](Benchmarks.md) lists the implemented metrics and the remaining noise limitations. Each CLI can generate a combined offline board. Additional metrics and long-duration gates remain proposed.

Add `neural-light bench [--gate cpu|gpu|long] [--out file]`. Record held-out RGB error, leakage and byte-matched probe comparisons from `Compare.swift`, layer accuracy, patch size and overlap error, CPU throughput and GPU frame cost. Document stable metric IDs in the README. Append one `studio.bench` schema 1 JSON record per metric to ignored `.bench/history.jsonl` with tool version, commit or `unknown`, dirty flag, UTC date, machine model, chip, memory, OS, gate, metric, value, unit, better direction, item, threshold and seed.

The proposed `studio-bench` command emits deterministic Markdown and standalone HTML with inline SVG trends, latest values, bounds and status. Separate machines and gates. Use the previous five clean runs per metric, median baseline and noise equal to 1.4826 times median absolute deviation with a floor of 1% of the baseline magnitude. Flag a worsening beyond three noise units, any threshold breach or any exact hash change. Show insufficient history explicitly. Let `--fail-on-regression` return a failing status.

Check every injected shift of at least four noise units on seeded histories. Target fewer than 1% false alarms across 100 noise-only series of 50 runs. Report misses and false alarms before adopting the rule. Test machine isolation, a single changed hash, absent metrics and renames via an alias map and byte-identical board regeneration.

### 0.2-S3 · Project envelope and persistent undo

The current `.nlightproject` is a flat JSON file. Keep its extension and embedded inputs. On first upgraded save, explain the change once and retain the original. Reserve the next available version after 2 with an inline `suite` block and a project-specific companion directory for history and derived files. Define copy, rename and recovery behaviour before enabling migration. Keep export files independent of this directory.

Specify `STUDIO_PROJECT.md` with `studio.project` schema 1, project UUID, tool, tool format version, creating version and references by kind, role, relative path and SHA-256 of the file or folder manifest. Use CryptoKit for hashes. Identify stale references and offer explicit relinking.

Journal scene import, layer assignment, curve changes, state groups, bake settings and training. Hash source scenes and persist model selection independently of the preview cache. Store sequence, operation, parameters and before/after hashes in `history/journal.jsonl`, deduplicated bytes in `history/objects/<sha256>` and position in `history/head.json`. Integrate the window’s UndoManager and `neural-light history list|undo|redo|verify`. Verify by replaying from the oldest retained step. Editing after undo discards redo. Prune oldest images first at a default 2 GB budget. Undo changes pointers only for training runs and never removes datasets or exports.

Run 1,000 sequences of 50 edits covering at least five real operation kinds. Require byte-exact initial and final states after undo and redo across relaunch. Warn and ignore a torn final line, detect altered content and retain exact replay within the pruned range.

## Migration and release evidence

Write format specifications before changing writers. Generate small golden fixtures with the existing project and asset writers. Load them in new readers, check equivalent results with optional sections absent and reject malformed lengths and unsupported versions. `Project.read` in [Types.swift](../Sources/Kit/Types.swift) uses v1 through eight layers and v2 above eight. Document the old reader’s rejection of a v2 project in a migration test. Provide and reopen a v1-compatible copy for representable content. Warn before omitting unsupported features.

Run the [release checks](Release.md), app and CLI fixtures, portable runtime tests and applicable hardware gates. Publish measured comparisons including failed targets, skipped gates and exact blockers. Keep the simpler reference as default when an approximation loses. List the pinned suite revision and observed feature status alongside the benchmark results. For comparisons needing an empirical limit, measure first and then allow 20% deterioration in the relevant direction. Keep hardware observations specific to the machine tested.
