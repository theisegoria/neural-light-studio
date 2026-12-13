# NLGT diffuse field format

The runtime file is little endian. Inputs are positions in metres and unit normals. Validate the complete byte range and 4-byte alignment with `nl_validate` before calling the C or Metal decoder. Host code supplies one gain per layer. Preserve old files when changing the number of light sources.

| Offset in bytes | Contents |
| --- | --- |
| 0 | Four bytes spelling NLGT |
| 4 | UInt32 version, 1 for 1–8 layers or 2 for 9–32 layers |
| 8 | UInt32 finest grid side in cells, a power of two from 4 to 128 |
| 12 | UInt32 layer count |
| 16 | Three Float32 components of the world origin |
| 28 | Float32 scalar extent, strictly positive |
| 32 | UInt32 total grid bytes |
| 36 | UInt32 weight count |
| 40 | Six reserved zero words |
| 64 | Three dense grids of 8-channel UInt8 features, followed by the decoder weights |

For side R the grid sides are R, R/2 and R/4, each with (side + 1)³ vertices in X-fastest order. Expand each channel with byte / 127.5 − 1. The decoder has 39 inputs and two 32-unit hidden layers. Its output width is 3 times the light count. Weights are row-major Float32 with the bias last in each row. There are exactly 2,336 + 99 × layers floats. There is no padding at the end.

Version 2 widens only the output projection and layer count range. The layer identifiers come from the stored order, `lamp0` through `lamp31`. They are not additional strings in the field. The companion curve file is separate. The current field has no state patches and a future patch directory needs a separate revision. Older readers reject version 2. A bake with eight or fewer layers continues to produce version 1.

The editor uses the same version selection in its JSON project. When reducing the layer count, the editor discards gains beyond the new count. Saving a copy with eight or fewer layers restores v1 readability but changes the emitter layout. Keep a separate copy of the original for the higher layer count.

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
