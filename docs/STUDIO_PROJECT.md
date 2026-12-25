# Studio project history 1

## Portable documents

A document keeps its existing JSON fields, filename and extension. A version 1 "suite" object adds history when the author chooses to keep it. Its fields are `format` equal to `studio.project`, `schemaVersion` 1, `projectId` (UUID), `tool` (CLI identifier), `toolFormatVersion` (current inner version), `createdWith`, `references` and `history`. The new schema has its own version so older tool readers can keep accepting their existing version numbers. Copying or moving one file carries every retained step and does not move an external dataset. A copied file retains the lineage UUID. The two files can diverge independently. There is no global index.

When you open a project in the editor or use it as command-line input, the visible settings must agree with the current history step. If they differ, keep the original file and check a copy with `history verify`.

Unmodified legacy JSON opens without an upgrade. Before enabling persistent history, consider whether old edits, inputs and dialogue text should travel with the document. Enabling it retains the exact first input, including its formatting, and previously recorded changes still in memory. Export a clean current copy with `history extract` before sharing. Saving with an older editor can remove the history block. Keep an enrolled copy separately. Runtime exports and game-facing documents are independent.

## On disk

The native single-file representation contains the head, newline-terminated JSON journal and a dictionary of Base64 object bytes under `suite.history`. This allows the system document writer to publish an entire snapshot in one save. Use `history unpack` to materialise an inspection folder containing `project.json`, `history/head.json`, `history/journal.jsonl` and `history/objects/<sha256>`. Use `history pack` to reconstruct a portable file. Inspection folders are read-only inputs for verification and packing. Keeping this folder alongside a project is optional.

Each step stores a monotonically increasing sequence number, an operation label, string parameters and complete before and after state descriptors. A descriptor includes the SHA-256 and byte count of the original payload, ordered object keys and an ordered reference list. Large string values such as embedded glTF data are split out so unchanged inputs cost one stored object across multiple edits. Every object key is a lowercase SHA-256 of its unmodified bytes. The head identifies the first input, oldest retained state, current cursor, number of steps, sequence high-water mark and SHA-256 of the journal. The cursor counts applied steps. Editing after undo removes redo records, retaining the sequence high-water mark. Undo and redo change the active state, never the contents of referenced files, caches, training run folders, datasets or exports.

The storage budget defaults to 2 GiB of unique decoded object bytes. The original input and active state must fit. Oldest history is pruned first, preserving a contiguous route to the current state. When necessary the farthest redo steps are removed next. Journal metadata, outer JSON and Base64 overhead are additional. A budget error must leave the prior timeline unchanged.

Verification checks the journal checksum, sequence order, every transition, the object hashes, reconstructed payload lengths and hashes, active state, tool and references. A single incomplete last line in an unpacked journal can be discarded with an explicit recovery warning and a bounded cursor. A complete but invalid record or corrupted stored object is an error. Verify recovered data before saving it under a new name.

## References

References contain kind, role, relative path and SHA-256. A directory reference uses its manifest. Paths stay within the document's parent directory. The current hash is checked independently of historical consistency. A changed or missing file is reported without replacing authored bytes. Relinking is an explicit undoable edit. References may require relinking after a move. Prefer a common project root for documents and assets.

## Using the command line

Run the tool’s own executable followed by the command below. Use the same project extension for an input and its output. Close the project window before changing its file with the CLI. Output paths must be new. Keep a separate copy before enabling history in place.

| Command | Effect |
| --- | --- |
| `history init PROJECT --out COPY` | Enable history on a fresh copy. Without `--out` this changes PROJECT. |
| `history list PROJECT` | Print the applied and redoable operations, sequence numbers and hashes. |
| `history apply PROJECT --from ANOTHER --op "Import settings"` | Record the other document’s current content. Keep this document’s identity and references. |
| `history undo PROJECT` or `history redo PROJECT` | Move the cursor one step and save the new active version. |
| `history budget PROJECT --bytes N` | Change the limit. Pruned history cannot be restored by raising it. |
| `history link PROJECT --kind mesh --role scene --file ASSET` | Pin a local file or folder manifest by hash. |
| `history relink PROJECT --role scene --file ASSET` | Accept a changed or moved reference. |
| `history unlink PROJECT --role scene` | Remove the pin. The file stays on disk. |
| `history verify PROJECT` | Check stored hashes, the chain and the tool’s reader for each retained document. Read the separate reference status fields for changes outside the archive. |
| `history extract PROJECT --out CLEAN` | Write the current document without history. Add `--original` for the exact initial bytes. |
| `history unpack PROJECT --out FOLDER` | Materialise the inspection tree in a new directory. |
| `history pack FOLDER --out COPY` | Validate and combine the inspection tree into a new portable file. |

A single-file save is atomic. An incomplete **inline** journal is an error, so opening or editing it cannot silently replace the document with an earlier state. For an incomplete last line in an **unpacked** journal, run `history verify FOLDER`, inspect the warning and cursor, then pack into a fresh file. The saved document is limited to 4 GiB including encoding overhead. Rejecting a change keeps the last saved content intact.

Project references describe dependencies for the author. Linking a model does not train it or change a running simulation. Exporting a history-free copy leaves visible authored data in place, including any embedded inputs. Review that content before sharing.
