# NLGT diffuse field format

The runtime file is little endian. Inputs are positions in metres and unit normals. Validate the complete byte range and 4-byte alignment with `nl_validate` before calling the C or Metal decoder. Host code supplies one gain per layer. Preserve old files when changing the number of light sources.

| Offset in bytes | Contents |
| --- | --- |
| 0 | Four bytes spelling NLGT |
| 4 | UInt32 version, 1 for 1–8 layers, 2 for 9–32 layers, 3 for geometry states |
| 8 | UInt32 finest grid side in cells, a power of two from 4 to 128 |
| 12 | UInt32 layer count |
| 16 | Three Float32 components of the world origin |
| 28 | Float32 scalar extent, strictly positive |
| 32 | UInt32 total grid bytes |
| 36 | UInt32 weight count |
| 40 | Six zero words for v1 and v2 or the state directory descriptor for v3 |
| 64 | Three dense grids of 8-channel UInt8 features, followed by the decoder weights |

For side R the grid sides are R, R/2 and R/4, each with (side + 1)³ vertices in X-fastest order. Expand each channel with byte / 127.5 − 1. The decoder has 39 inputs and two 32-unit hidden layers. Its output width is 3 times the light count. Weights are row-major Float32 with the bias last in each row. There are exactly 2,336 + 99 × layers floats. There is no padding at the end.

Version 2 widens only the output projection and layer count range. The layer identifiers come from the stored order, `lamp0` through `lamp31`. They are not additional strings in the field. Display names travel in an optional [`.nlightnames` sidecar](Lights.md#names-beside-an-exported-field). The companion curve file is separate. Only v3 adds the optional patch directory. Older readers reject version 2. A bake with eight or fewer layers continues to produce version 1.

The editor uses the same version selection in its JSON project. A project with [explicit lights](Lights.md) uses project version 4 whatever its layer count or geometry states, or version 5 when any of them is a spot or directional light. The field it exports keeps the NLGT version above. When reducing the layer count, the editor discards gains beyond the new count. Saving a copy with eight or fewer layers restores v1 readability but changes the emitter layout. Keep a separate copy of the original for the higher layer count.

## Curve ABI

Call `nl_gain` with a kind (0 steady, 1 flicker, 2 fail, 3 restore or 4 scripted), nonnegative seconds, nominal gain, rate in Hz, fractional depth, duration in seconds, a 32-bit seed and optional interleaved Float32 time and gain keys. Count means key pairs. Scripted keys increase strictly in time and interpolate linearly. Outside the keyed interval hold the nearest endpoint. Flicker uses a deterministic integer hash at each rate step. Failure holds zero once its duration expires. Restoration uses a linear ramp to nominal gain. The host validates curve parameters before evaluation.

## NLP1 hinged-door sidecar

A door export contains an ordinary `Closed.nlight`, an optional `Open.nlightpatch`, `Door.json` and both decoder sources. NLGT v1 and v2 have no embedded state table. This preview supports **one group** with one alternative and all light layers. `Door.json` names the group and endpoints and records the opening angle, preview gains, evaluation settings, byte counts, timing and errors. With no active cells the report has zero patch bytes and a reason. Load only the base in that case.

NLP1 has ten little-endian UInt32 words, then two bitsets and a packed array. Bit 0 is the least significant bit of the first byte. R is the finest grid side, N is the total number of vertices in all three grids, equal to the NLGT grid byte count divided by eight.

| Offset | Value |
| ---: | --- |
| 0 | ASCII NLP1 |
| 4 | Version 1 |
| 8 | FNV-1a 32-bit fingerprint of the complete base file |
| 12, 16 | R and light count, matching the base |
| 20 | All low light-count bits set, other bits zero |
| 24, 28 | Number of active cells and replaced vertices |
| 32 | Payload offset, exactly 40 + R³/8 + ceil(N/8) |
| 36 | FNV-1a 32-bit fingerprint of bytes from offset 40 through EOF |
| 40 | R³ finest-cell bits in X-fastest order |
| 40 + R³/8 | N vertex bits in NLGT grid order, zero-padded to a byte |
| Payload offset | Eight bytes per set vertex bit in increasing index order, no trailing data |

The replacements use the same scale and bias as the base, byte / 127.5 − 1. The fingerprints catch accidental mismatches and corruption. They provide no authentication. Use the [C99 header](../Runtime/nlight_decoder.h) to validate sizes, bit counts and fingerprints before using the patch on either processor.

```c
/* All inputs remain alive through sampling. Supply a separate 4-byte
   aligned output allocation with exactly fieldBytes usable bytes. */
if (!nl_prepare_door(base, fieldBytes, patch, patchBytes, 1.0f, prepared, fieldBytes))
    return 0;
nl_decode_door(base, prepared, patch, weight, position, normal, gains, rgb);
```

Prepare once at load time. At each sample use the finest cell containing the normalized position, with lower faces inclusive and upper faces exclusive. The outer positive boundary maps to the final cell. Outside the field or an active cell, or at weight zero, evaluate the unchanged base. At weight one evaluate the prepared field. Between these weights blend decoded RGB. No per-sample allocation is needed. For the experimental single decode, prepare again with the desired fractional weight and sample at weight one. Preparation rounds interpolated grid bytes to the nearest integer.

The [Metal shader](../Runtime/nlight_decode.metal) uses the same mask and cell convention. Dispatch one thread per sample with `decodeDoorSamples`. Bind the base, interleaved world position and unit normal pairs (16-byte float3 stride), layer gains, RGB output (16-byte stride), prepared field, sidecar and Float32 weight to buffers 0 through 6 respectively. The host must validate and prepare the endpoint first. No overlap order is defined because one alternative is supported.

## NLGT v3 · Independent geometry states

A project with `stateGroups` uses project version 3. The author selects the zero-based mesh node indices of the embedded glTF scene. Each group has a name, a base name, a pivot in world metres, and one or more non-base variants with a name, positive-Y yaw in degrees and a translation in world metres. Transform the original world position around the pivot, then translate. Assign each mesh-bearing node to at most one group. Use the stationary mesh triangles as receivers and the entire transformed mesh for occlusion and bounce lighting. Keep the original field origin and extent for every trace. A missing group list retains the ordinary project and NLGT layouts.

File version 3 preserves the 64-byte header, three grids and one set of weights. Its six extension words are the size of the plain field, the number of non-base rows, the number of groups, the total file size, the fingerprint of the original v1/v2 field and the fingerprint of the entire tail after that field. The same FNV-1a check as NLP1 applies. The original header is recovered by choosing 1 or 2 based on layer count and zeroing words 10 through 15. This is an integrity check only. Grid side is at most 16 for this version.

Immediately after the weights come 1–64 rows of 144 bytes each. Use little-endian UInt32 values in the first 48 bytes.

| Byte | Meaning |
| --- | --- |
| 0, 4 | Zero-based group and one-based variant within the group. Variant zero is the original pose. |
| 8, 12 | Absolute byte offset of the NLP1 data and its byte count |
| 16 | Layer bit mask, least significant bit for lamp 0 |
| 20, 32 | Lower XYZ and exclusive upper XYZ of the finest-grid cell box |
| 44 | Reserved zero |
| 48, 80, 112 | Group, base and variant names in UTF-8, each occupying 32 bytes with NUL padding |

Rows are contiguous by group and variant, in author order. Names must be unique in their scope and fit 31 UTF-8 bytes. Patches follow the table contiguously in row order with no padding. Zero offset, size, mask and box mean no patch. The row remains selectable. The payload retains NLP1’s exact bitmaps, fingerprint, full latent vector and fixed channel scale and bias. The row mask restricts which output layers receive a correction. A box bounds the active cells. Use the cell bitmap inside it to exclude unchanged space. Changed cells come only from training receivers exceeding a relative 2% threshold on a lamp, using 0.001 as the minimum local norm.

### Host binding

Validate once with `nl_validate`. Allocate `nl_state_bytes` bytes aligned to four bytes. Call `nl_state_prepare` with this buffer to reconstruct the plain base and one field-sized slot per row. The first slot is the base. The caller owns both buffers and keeps them immutable for sampling. Set one finite Float32 weight in [0,1] per row and choose at most one nonzero variant per group. Check selections with `nl_state_weights`. All zero selects the base. Host logic drives the weights.

Use `nl_decode_states` for ordered output blending. For each active cell, interpolate each affected lamp from its current value toward the variant’s predicted irradiance, iterating groups in table order. Later groups therefore control the shared lamps at weight one. Other lamps retain their previous values. Accumulate the lamp contributions in light order. Positions outside the field or outside all selected cells retain the original field result. The experimental latent path prepares fractional replacements using `nl_state_prepare` with a weight vector, then samples those rows with weights of one. Rebuild this experimental buffer when weights change.

The Metal entry point `decodeStateSamples` binds the original validated file, interleaved float3 positions and normals, lamp gains, output RGB, the prepared field buffer and the row-weight vector at indices 0–5. Dispatch exactly one thread per query. Files without state groups use the original fast path. The older single-door sidecar remains independent.

## NLPG v1 · Equal-size probe baselines

An `.nprobe` file stores one baseline, independent of the NLGT model. Validate the entire immutable little-endian file once with `nl_probe_validate`. Supply a position in metres, unit normal and gain array to `nl_probe_decode`. A null gain pointer selects unit gains. For Metal use `decodeProbeSamples` with the same bindings as `decodeSamples`. The two paths read coefficients directly from the file, without a decompression buffer.

| Offset | Contents |
| --- | --- |
| 0, 4 | Magic NLPG, UInt32 version 1 |
| 8, 12, 16 | UInt32 probe dimensions X, Y and Z, each 2…32 |
| 20, 24, 28 | UInt32 lamp count 1…32, basis size 4 or 9, visibility flag 0 or 1 |
| 32, 36 | UInt32 scalar count N and binary32 prefix length W |
| 40, 52 | World-space origin XYZ and cube extent, all Float32 |
| 56, 60 | UInt32 total bytes and FNV-1a 32 checksum covering the first 60 bytes followed by the payload |
| 64 | W binary32 scalars followed by N − W binary16 scalars |

With C probes, L lamps, B basis terms and V visibility, N = 3 C (L B + V). Start with 2 × 2 × 2 probes. Grow X, Z, Y in order while the half-precision layout fits. Spend the remaining two-byte units on the first W scalars in order. The resulting 64 + 2 (N + W) bytes match the NLGT field exactly. Every scalar belongs to the fit. All planes use X-fastest order, then Y, then Z.

Visibility adds three leading planes for the normalized mean surface position. Next come the coefficient planes in basis, lamp, RGB order. The basis is 1, x, y, z, xy, yz, 3z² − 1, xz, x² − y² for the unit normal, truncated to four terms for first order. Each cell-centred trilinear weight may be attenuated by exp(−8 Y |dot(position − mean, normal)|) where Y is the vertical grid dimension. Clamp negative irradiance per probe and lamp to zero. Divide the weighted sum by the weight sum with a floor of 1e−8. The [engine guide](Engine.md#equal-size-comparison) describes the shared evaluation set.

## Optional NLRC v1 · State corrections

An opt-in bake writes `States.nlrc` beside the ordinary `States.nlight` v3 file. Existing readers ignore this separate file. The model and ordinary ordered decoder are unchanged. The companion is bound to the complete model by the existing 32-bit FNV-1a fingerprint. This is an integrity check for trusted game assets. Never reuse it after changing a model.

All words are little-endian UInt32 unless marked Float32. A 32-byte header holds magic `NLRC`, version 1, the model fingerprint, number of correction rows (1–8), lamp count, total bytes, fingerprint of bytes after the header and zero. The total is capped at one quarter of the plain base field size, up to 65,536 bytes.

Each row has a 16-byte header with the first and second zero-based variant rows, bin count (1–96) and positive Float32 quantisation scale. Equal indices designate a midpoint. Otherwise the first index must precede the second, from different groups. Both must carry nonempty patches with at least one common lamp. Repeated pairs are invalid. Each bin stores one UInt8 key followed by three signed Int8 values per lamp in model order, excluding −128. Bins are sorted by strictly increasing key. Each row ends with zero padding up to the next four-byte boundary.

Use a validated model and full output-blend endpoints. Select only the active cells in the original patch bitsets. A pair requires both active cells. At most two nonempty variant weights may be nonzero for corrections. More active variants fall back to ordered blending. Let A be the axis of the largest absolute normal component, breaking ties X then Y then Z. Compute U and V on axes (A + 1) mod 3 and (A + 2) mod 3 by truncating normalised model coordinates times four and clamping to 0–3. Key = 16 × (2A + sign) + U + 4V, with sign 1 for negative and 0 otherwise.

Begin with ordinary ordered per-lamp RGB. Add the bin's signed values times the row scale to common lamps, weighted by 4t(1−t) for a single midpoint or by the product of both variant weights for a pair. Attenuate a midpoint by one minus each later replacement weight on that lamp and cell. Missing bins make no contribution. Clamp each final lamp channel to zero or above before applying gains. A single full endpoint, a no-op or a position outside all active patches receives no correction. The experimental latent blend is separate and must not use these corrections.

Validate through `nl_validate_corrections` once after reading the companion. Use `nl_decode_corrected_states` in C or `decodeCorrectedStateSamples` in Metal with the same buffers as `decodeStateSamples` and the validated companion at buffer 6. Hold the model, prepared endpoint fields and companion immutable until the dispatch finishes.

## Optional NLRC v2 · Three overlapping groups

Version 2 retains the v1 header, fingerprints, byte limits, bin layout, bindings and entry points. It permits up to ten correction rows and requires at least one triple. The writer uses v1 when no triple is fitted. The field itself stays NLGT 3. A v1-only reader must reject a v2 companion and may still use the ordinary field.

The [joint estimator](GeometryStates.md#fit-overlapping-poses-together) writes the same NLRC versions. Its training pose count lives in the optional report field `corrections.jointFitPoses`. Runtime callers need no new flags, inputs or decoding code.

Each 20-byte row header stores `i, j, k, binCount, scale` with a Float32 scale. All three indices address variant rows. A midpoint repeats one index three times. A pair uses `i < j = k`. A triple uses `i < j < k`. Distinct indices require distinct groups, nonempty patches and at least one lamp in common across all three. Reject duplicate tuples. The writer selects only triples with a common active cell.

Version 2 distinguishes an interior partition from a parallel outer wall. Add 96 to the v1 key when the normalised position along the dominant normal axis is in [0.25, 0.75). Keys are 0…191, stored in the same byte. A row has 1…192 bins.

Count positive weights on nonempty variants. Four or more select ordinary ordered blending. Otherwise, in each lamp and cell, start with ordered RGB and apply matching correction bins as follows.

* A midpoint retains the v1 factor, including multiplication by `1 − weight` for **each** later replacement affecting the lamp and cell.
* A pair starts at the product of its two weights. When a third variant affects that lamp and cell, multiply by one minus its weight. Otherwise keep the pair in full.
* A triple applies only in the intersection of the three cell masks and lamp masks. Multiply its residual by the product of the three weights. This row learns the full three-group residual against ordered blending, so a fully weighted triple replaces the pair terms in that intersection.

Missing bins add zero. Clamp after summing all corrections. As one of three weights approaches zero, the corrected result converges to the remaining pair. With three full weights, a missing triple bin leaves the ordered value in the common region. No motion or geometry is encoded in the companion.
