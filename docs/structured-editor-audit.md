# Container audit implementation
The WQFiles editor opens formats from byte evidence rather than assuming the extension is correct. The sample backups are not committed; only synthetic fixtures are used in CI.

| Item | Implementation | Limits |
|---|---|---|
| 1 JSON large | 64 MiB / 500,000 values. Containers from 256 KiB use a UTF-8 byte-span index. Edits replace only touched scalar tokens | Physical device rendering not exercised by CI |
| 2 Detection | Header/footer and validated structured contents before media suffixes. MessagePack uses its 16 MiB budget. Extensionless Base64 with a recognized structured payload opens directly | Unknown proprietary files remain raw |
| 3 Lazy / search | Cancellable depth-first cursor resumes at the previous child and returns pages of 300 matches plus their ancestors | An exhaustive unsuccessful search must inspect every candidate. The source and compact index are in memory |
| 4 MessagePack | Ordered maps, duplicate keys, non-string keys, arrays, ext, sequential objects; raw no-op preservation | Ambiguous sequences need explicit Open As |
| 5 Protobuf framing | 32-bit LE payload length plus zero padding, recalculated within fixed capacity | Unknown capacity growth not attempted |
| 6 Keyed archives | UID navigation without unarchiving arbitrary classes, structural insert/delete/reorder disabled | UID description fallback only, not a full object-class serializer |
| 7 Base64 | UTF-8, JSON, MessagePack, binary plists (including keyed-archive UID leaves), candidate Protobuf wire messages, folded payloads and line records. Retains original bytes on no-op and rebuilds recognized layers on edit | Conservative binary auto detection; unrecognized binary displayed as hex |
| 8 LevelDB | SSTable physical record parser, masked CRC32C, raw Snappy, prefix-compressed keys | No manifest/log replay or custom comparator; read-only |
| 9 FlatBuffers FBLP | Root table, vtable, offsets and raw field slots | No schema, read-only; possible relative targets labeled candidates |
| 10 LMDB/BinaryCookies | LMDB physical page inspection, cookie page/record offsets and fields | Read-only; LMDB pages can be stale, cookie trailer not regenerated |
| 11 Specialized viewers | ExecuTorch ET12 root-table inspection, Hermes header metadata | No model execution or bytecode disassembly |
| 12 Tests | Synthetic large JSON, nested protobuf/framing, MessagePack, Base64, SSTable CRC corruption, FlatBuffers, archive UID; validate candidate roundtrip before file mutation | CI host and SDK tests do not replace device tests |

References: [LevelDB table format](https://github.com/google/leveldb/blob/main/table/format.h), [Snappy raw format](https://github.com/google/snappy/blob/main/format_description.txt), [MessagePack specification](https://github.com/msgpack/msgpack/blob/master/spec.md), [FlatBuffers](https://github.com/google/flatbuffers), [LMDB](https://github.com/LMDB/lmdb), [BinaryCookies](https://github.com/interstateone/BinaryCookies), [Hermes](https://github.com/facebook/hermes).

A successfully decoded wire format is not proof of the vendor's schema. Unverified proprietary formats (Pando, SPCO, AAPL, QPL) are not rewritten. Never publish private application backups as test fixtures.

The large JSON index uses the MIT-licensed [jsmn tokenizer](https://github.com/zserge/jsmn/tree/25647e692c7906b96ffd2b05ca54c097948e879c). WQFiles validates the separators, UTF-8, escapes and number grammar and records direct child offsets. [Blackbox Protobuf](https://github.com/nccgroup/blackboxprotobuf) and [Construct](https://github.com/construct/construct) are references. The iOS editor uses its native wire codec. Candidate inference supplies field numbers and wire types only.
