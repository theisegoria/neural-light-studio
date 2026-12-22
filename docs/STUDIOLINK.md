# Studio Link 1.0

Use this local, single-consumer queue for development builds on the same Mac. No sockets, background services or network connections are involved. Start a receiver in a trusted channel directory inside `~/Library/Application Support/StudioLink`. A receiver validates bytes and returns a ticket. The host still validates the tool format, maps the asset ID and chooses its own safe swap point before acknowledging. CRC detects accidental damage. It provides no authentication. Use channels only with trusted processes in your own account.

## Send and check

```sh
face-animation link send Arc.facetrack --channel preview --id dialogue
face-animation link status --channel preview --seq 1
```

The send prints the ticket as JSON. Pass its actual sequence to status. The default ID is the input basename without its extension. Channel and ID are 1–64 ASCII letters, digits, underscores or hyphens. Choose a unique ID per asset within a channel. CLI senders accept their own tool's kinds. For isolated tests, set `STUDIO_LINK_ROOT` to an absolute path of an existing private directory. The receiving app must see the same directory.

Wire version 1 uses canonical compact UTF-8 JSON with sorted ASCII keys and unescaped path separators. Schema and payload versions are integers. Here is a structural example. Actual sizes and CRCs depend on the payload.

```json
{"assetId":"dialogue","assetKind":"facetrack","authority":"presentation","bytes":23500,"crc32":12345678,"format":"studiolink.ticket","formatVersion":3,"path":"asset-1.facetrack","schemaVersion":1,"seq":1,"tool":"face-animation","toolVersion":"0.1.0"}
```

| Tool | Kinds and accepted major versions | Authority |
| --- | --- | --- |
| neural-motion | nmotion 1–3 | presentation |
| neural-skin | nskinmodel 1–4 | presentation |
| haptic-composer | hapticrules 1–2 | presentation |
| neural-light | nlight 1–3, nlightcurves 1 | presentation |
| terrain-studio | terrain_bundle 1 | simulation |
| terrain-studio | terrain_scatter 1 | presentation |
| svo-bake | svo 1–2, svoedits 1–2 | presentation |
| face-animation | facetrack 1–3, facestyle 1–3 | presentation |

The sender and inspection host recognise the optional NMOT 3 recovery set, NSKN 4 reaction data and NLGT 3 geometry table. The link verifies transport integrity and the declared format version. An engine must still check every model with the corresponding reader before swapping it. Hosts with older decoders should reject the update and keep their previous asset.

Only the simulation authority should accept terrain changes and replicate them to clients. Treat any presentation asset that affects gameplay as an authoritative change too. The sample receiver rejects simulation by default. Never accept a ticket solely because its CRC passed.

## Publication and retention

A channel-wide writer lock serialises sequence assignment across tools and processes. Sequence numbers are positive UInt64 values, increasing globally and therefore per sender. Publish `asset-N.KIND` followed by `ticket-N.json` followed by `head`. Each file is staged, synced and renamed on the same volume. The head is the commit point. It contains one line per live ticket, in ascending order, with decimal sequence, kind and asset ID separated by single spaces and terminated by LF. Readers ignore unpublished files. A new sender can replace abandoned files at the next slot. A single active receiver consumes the channel. It resumes past existing acknowledgements on restart. Do not reuse a deleted channel while it is open.

Keep the most recent 32 records per kind and asset ID, including acknowledged records. A channel supports at most 4,096 retained records. Pruning follows publication. A long-paused consumer can miss superseded assets. Copy or open the needed payload promptly. Counts and CRC-32/ISO-HDLC cover the exact bytes at the ticket path. Maximum payload size is 1 GiB.

A final acknowledgement in `ack-N.json` contains `format` equal to `studiolink.ack`, `schemaVersion` 1, `seq`, `status` equal to `applied` or `rejected`, and a short printable ASCII `message`. Publish it only after the operation has succeeded or failed definitively. An absent acknowledgement is pending while the sequence remains in the head.

## Voxel snapshots and edit logs

A sender reads the major version from the original SVOB or SVOE header. A version 2 stream retains the directory, generations, empty entries and chunk checksums. A version 2 log carries brick samples. Both travel byte for byte, in the same ordered queue as version 1. Ticket schema 1 and the presentation authority remain unchanged. Sending a file never converts it.

Set `SL_SVO_MAX_VERSION` to 1 before including the C header in a host with v1 decoders only. Such a host rejects a v2 update with the kind, offered version and maximum supported version in the acknowledgement and continues polling. The default maximum is 2 for both voxel kinds. Older unmodified headers continue to reject v2 with their original generic message.

The host checks the complete octree or edit log before applying a ticket. Check SVOE against the CRC and length of the canonical unedited SVOB v1 base and the expected logical edit count. A stream generation is separate from the channel sequence and the edit count. Keep the last valid scene until the host has validated and installed the update.

## Terrain

The whole .terrain folder is one binary payload. Scatter-only sends use the same container with its manifest and scatter files, and omit the simulation rasters. The receiver checks the envelope and paths. The host checks the terrain layout and all expected layers. Integers are unsigned and little-endian. The header is ASCII `SLB1` and a 32-bit member count. Each member is a 16-bit UTF-8 name length, a 64-bit data length, the name bytes and the unmodified file bytes. Names are sorted by ASCII bytes, unique and relative, with optional `scatter/` and `volume/` directories. Symbolic links, special files, dot components and hidden names are forbidden. No compression is used. The caller owns the input bytes for the duration of iteration.

Terrain 1.3 full sends include the combined scene, height raster and three named volume files. The sender validates dimensions, brick offsets, member lengths and CRCs before publishing. A scatter-only update excludes the mesh, height field and volume data. The C99 reader accepts exactly `volume/bricks.json`, `volume/sdf.i16` and `volume/material.u8` together with a nonempty height raster and scene. Earlier readers reject this extension. The host remains responsible for validating physical consistency, interpreting the manifest and deciding whether to apply the update.

## Native editor

Choose **Send to Game** in the toolbar or press ⌥⌘L. Select a channel or enter a new name and a stable asset ID for the host. **Send Now** exports a snapshot in a private temporary folder and sends the normal runtime format. Haptic Composer sends the editable rules document, which can contain embedded event data. **Send File** accepts previously exported files, including sidecars. For whole terrain use a .terrain folder. Choose **Send scatter layers only** to omit the simulation rasters.

**Send on save** starts off for each document. Enabling it publishes after a successful document write, including automatic saves. A new write within 500 ms replaces the queued snapshot. A change to the channel, asset ID or authority turns off automatic sending. The popover checks for a host reply twice per second while visible. Closing the popover stops status polling. Closing the document ends the session. Training and export time varies by tool and project size.

## Host integration

Compile the inspection example with the matching header. Provide an existing channel folder. The inspector consumes pending tickets and rejects them with an explanation. Use an isolated test channel. It will not change a running game.

```sh
mkdir -p build
cc -std=c99 -O2 -IRuntime Examples/receiver.c -o build/receiver
build/receiver "$HOME/Library/Application Support/StudioLink/preview"
```

Open a channel with `sl_open(directory, allocator)` and finish with `sl_close`. Pass NULL for the default allocator. A single host owns the handle. Call `sl_poll(link, &ticket)` until it returns `SL_IDLE`. It returns `SL_READY` with a borrowed, open descriptor available via `sl_asset_fd(link)`. Use pread, map or duplicate that descriptor to retain an asset. A file can age out of the channel while you use it. Check semantic compatibility with the runtime, including schema, layer IDs, active base asset and authority. Apply a valid update at the next appropriate frame boundary. Call `sl_ack(link, ticket.seq, "applied", "frame 42")` or use `"rejected"` and the reason. Retry an unsuccessful acknowledgement before polling again. The receiver closes its descriptor after acknowledgement.

The receiver acknowledges invalid tickets, sizes, CRCs and unsupported versions as rejected and returns `SL_REJECTED`. Continue polling for later valid updates. Stop on `SL_IO` or `SL_INVALID` and check the channel and any pending acknowledgement. To inspect a mapped terrain payload, call `sl_bundle_open` and then `sl_bundle_next` for each entry. Pointers borrow the mapped bytes.

The idle path checks a single file stamp. Verification reads the entire changed asset. For large assets keep polling and validation off the render thread, then pass the prepared state to the thread that owns the swap. The header creates no threads. Simulated process death is covered by a local transaction journal. The next writer recovers pending retirement or abandoned payloads before publishing. There is no guarantee against storage failure or power loss.

## Document privacy

For a manually selected `.hapticrules` or `.facestyle` document, the sender removes the top-level `suite` field before publishing the payload and computing its size and checksum. This keeps retained undo steps, earlier inputs and reference paths on the authoring side. A plain asset travels byte for byte. The selected source file stays unchanged. Visible fields can still contain authored text or inputs, so review the current content before sending.
