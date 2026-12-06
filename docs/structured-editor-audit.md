# Container audit implementation
The WQFiles editor opens formats from byte evidence rather than assuming the extension is correct. The sample backups are not committed; only synthetic fixtures are used in CI.

| Item | Implementation | Limits |
|---|---|---|
| 1 JSON large | 64 MiB / 500,000 nodes, large field and raw text pages | Physical device rendering not exercised by CI |
| 2 Detection | Header and footer checks before media suffixes; explicit Open As | Unknown proprietary files remain raw |
| 3 Lazy / search | Deferred wrapped strings, background cancellable row search, 300-row increments | Initial tree is still in memory, not mmap |
| 4 MessagePack | Ordered maps, duplicate keys, non-string keys, arrays, ext, sequential objects; raw no-op preservation | Ambiguous sequences need explicit Open As |
| 5 Protobuf framing | 32-bit LE payload length plus zero padding, recalculated within fixed capacity | Unknown capacity growth not attempted |
| 6 Keyed archives | UID navigation without unarchiving arbitrary classes, structural insert/delete/reorder disabled | UID description fallback only, not a full object-class serializer |
| 7 Base64 | Binary records, text/JSON/MessagePack wrappers, multiple lines, JSON/plist integration | Conservative binary auto detection; unrecognized binary displayed as hex |
| 8 LevelDB | SSTable physical record parser, masked CRC32C, raw Snappy, prefix-compressed keys | No manifest/log replay or custom comparator; read-only |
| 9 FlatBuffers FBLP | Root table, vtable, offsets and raw field slots | No schema, read-only; possible relative targets labeled candidates |
| 10 LMDB/BinaryCookies | LMDB physical page inspection, cookie page/record offsets and fields | Read-only; LMDB pages can be stale, cookie trailer not regenerated |
| 11 Specialized viewers | ExecuTorch ET12 root-table inspection, Hermes header metadata | No model execution or bytecode disassembly |
| 12 Tests | Synthetic large JSON, nested protobuf/framing, MessagePack, Base64, SSTable CRC corruption, FlatBuffers, archive UID; validate candidate roundtrip before file mutation | CI host and SDK tests do not replace device tests |

References: [LevelDB table format](https://github.com/google/leveldb/blob/main/table/format.h), [Snappy raw format](https://github.com/google/snappy/blob/main/format_description.txt), [MessagePack specification](https://github.com/msgpack/msgpack/blob/master/spec.md), [FlatBuffers](https://github.com/google/flatbuffers), [LMDB](https://github.com/LMDB/lmdb), [BinaryCookies](https://github.com/interstateone/BinaryCookies), [Hermes](https://github.com/facebook/hermes).

A successfully decoded wire format is not proof of the vendor's schema. Unverified proprietary formats (Pando, SPCO, AAPL, QPL) are not rewritten. Never publish private application backups as test fixtures.
