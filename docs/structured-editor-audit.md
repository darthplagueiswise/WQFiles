# Container audit implementation
This branch includes the stable upstream WQFiles v0.9.50 (build 124). The WQFiles editor opens formats from byte evidence rather than assuming the extension is correct. The sample backups are not committed; only synthetic fixtures are used in CI.

| Item | Implementation | Limits |
|---|---|---|
| 1 JSON large | 64 MiB / 500,000 values. Containers from 256 KiB use a UTF-8 byte-span index. JSON Fields expands groups in place and supports native boolean switches. JSON Text edits the complete source within the byte limit | Physical device rendering not exercised by CI |
| 2 Detection | Header/footer and validated structured contents before media suffixes. MessagePack uses its 16 MiB budget. Extensionless Base64 with a recognized structured payload opens directly | Unknown proprietary files remain raw |
| 3 Lazy / search | Cancellable field search continues across batches. Text mode searches across pages and jumps by line number | An exhaustive unsuccessful search must inspect every candidate. The source and compact index are in memory |
| 4 MessagePack | Ordered maps, duplicate keys, non-string keys, arrays, ext, sequential objects; raw no-op preservation | Sequential objects need a matching filename hint and valid binary contents |
| 5 Protobuf framing | 32-bit LE payload length plus zero padding. Import Blackbox Protobuf type definitions to edit named, typed values inside raw or framed messages and Base64 records | Fixed frame capacity. Definitions are scoped to the open message |
| 6 Keyed archives | UID references and an expanded object table without unarchiving arbitrary classes, structural insert/delete/reorder disabled | UID description fallback only, not a full object-class serializer |
| 7 Base64 | UTF-8, JSON, MessagePack, binary plists (including keyed-archive UID leaves), candidate Protobuf wire messages, folded payloads and line records. Retains original bytes on no-op and rebuilds recognized layers on edit | Conservative binary auto detection; unrecognized binary displayed as hex |
| 8 LevelDB | SSTable physical record parser, masked CRC32C, raw Snappy, prefix-compressed keys | No manifest/log replay or custom comparator; read-only |
| 9 FlatBuffers FBLP | Root table, vtable, offsets and raw field slots | No schema, read-only; possible relative targets labeled candidates |
| 10 LMDB/BinaryCookies | LMDB physical page inspection, cookie page/record offsets and fields | Read-only; LMDB pages can be stale, cookie trailer not regenerated |
| 11 Specialized viewers | ExecuTorch ET12 root-table inspection, Hermes header metadata | No model execution or bytecode disassembly |
| 12 Tests | Synthetic large JSON, Protobuf framing checked against Blackbox Protobuf and Construct, MessagePack, Base64, SSTable CRC corruption, FlatBuffers, LMDB, BinaryCookies, ExecuTorch, Hermes and archive UID. Candidate round-trip before file mutation | CI host and SDK tests do not replace device tests |

References: [LevelDB table format](https://github.com/google/leveldb/blob/main/table/format.h), [Snappy raw format](https://github.com/google/snappy/blob/main/format_description.txt), [MessagePack specification](https://github.com/msgpack/msgpack/blob/master/spec.md), [FlatBuffers](https://github.com/google/flatbuffers), [LMDB](https://github.com/LMDB/lmdb), [BinaryCookies](https://github.com/interstateone/BinaryCookies), [Hermes](https://github.com/facebook/hermes).

A successfully decoded wire format is not proof of the vendor's schema. Unverified proprietary formats (Pando, SPCO, AAPL, QPL) are not rewritten. Never publish private application backups as test fixtures.

The large JSON index uses the MIT-licensed [jsmn tokenizer](https://github.com/zserge/jsmn/tree/25647e692c7906b96ffd2b05ca54c097948e879c). WQFiles validates the separators, UTF-8, escapes and number grammar and records direct child offsets.

## Protobuf type definitions

Open a Protobuf file and use **… → Import Protobuf Type Definitions…** to apply a JSON type definition. In a Base64 view, touch and hold the Protobuf record to get the same action. The editor accepts a numbered Blackbox Protobuf typedef or an export containing `typedef`. It checks that the types fit the existing fields and validates that applying them alone preserves the bytes.

Definitions can specify field names, integer and fixed-width numeric types, floats, doubles, strings, byte fields, packed numeric lists and nested `message_typedef` objects. WQFiles also accepts `bool` for the wire values 0 and 1. Use inline definitions for nested messages. Named external types and alternate layouts require flattening first. Fields outside the definition keep their existing wire interpretation.

CI uses [Blackbox Protobuf](https://github.com/nccgroup/blackboxprotobuf) to independently encode the synthetic message and [Construct](https://github.com/construct/construct) to build its fixed-capacity frame. The test compares the output after editing in the native codec with the independently generated file byte for byte. The same test covers the Base64 wrapper.

## Expanded editors and JSON Text

Plist dictionaries, arrays, and recognized embedded payloads show their children in the same list. Use the plus in a collection row to add to that collection. Swipe a plist key to rename it, or an array item to move it. The database editor shows tables, rows and columns on the database screen. Long-press a table name for CSV export.

CoreServicesStore v2 files are detected by their `bdsl` header and validated catalog. The read-only view follows each table's hash buckets and resolves supported bundle, plug-in and type strings. It also displays validated embedded binary plists. The other tables expose record sizes and offsets. The [JJTech LaunchServices parser](https://github.com/JJTech0130/launchservices/blob/main/launchservices/csstore.py) is the format reference. The test fixture covers active entries, deleted entries and invalid offsets.

A tap on a valid JSON container opens **JSON Fields**. Keys, arrays and decoded children appear inline in one scrolling list. Search retains the ancestors of each match. Long lists load successive batches as you scroll. Base64 and other recognized wrapped values use the same round-trip codecs as the plist editor. Use **⋯ → JSON Text** to edit keys, add or remove entries, and work with the original source. The text editor uses a monospace font, syntax coloring, document-wide search and Go to Line. If structure parsing cannot open a file named `.json`, it opens in text mode so the source can be inspected or corrected.

JSON Text reads up to 64 MiB for editing and only lays out one bounded page at a time. [yyjson 0.13.0](https://github.com/ibireme/yyjson/tree/6447536015f3d600f3d65323b10976103b337ca7) validates the complete edited UTF-8 before writing. The editor writes the original text with the requested edits and preserves a UTF-8 BOM where present. Duplicate keys, untouched numeric spellings, key order and line endings remain in the source.
