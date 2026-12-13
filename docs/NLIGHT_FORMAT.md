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
