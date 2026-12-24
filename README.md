# arrow-variant

Pure-Crystal implementation of the Apache Parquet / Apache Iceberg v3 Binary `Variant` v1 specification (`Arrow::Variant`) with zero-copy navigation, fast JSON encoding/serialization, and lossless columnar subcolumn shredding.

Part of the [arrow-cr](https://github.com/arrow-cr) workspace.

## Features

- **Spec-Compliant Binary Variant v1 Metadata (`Arrow::Variant::VariantMetadata`)**: Zero-copy field dictionary over raw `Bytes` with O(log N) binary search when sorted, variable-width 1–4 byte offsets, and `build` / `build_presorted` builders.
- **Single-Pass Binary Encoding (`Arrow::Variant::VariantEncoder` & `FastJsonEncoder`)**: Direct UTF-8 JSON-to-Variant encoding without `JSON::Any` DOM allocation, plus typed `VariantValue` encoding for `Int8`–`Int64`, `Float32`/`Float64`, `VariantDecimal` (Decimal4/8/16), `VariantDate`, `VariantTimestamp`, `VariantTimestampNTZ`, `Binary`, short/long `String`, `Array`, and `Object`.
- **Zero-Copy Navigation & Fast JSON Output (`Arrow::Variant::VariantRef`)**: Stack-allocated cursor with O(log N) object field lookup (`#get`), O(1) array indexing (`#get_index`), JSONPath navigation (`#get_path`), and SWAR + Dragonbox direct JSON serialization (`#to_json`).
- **Self-Contained Framing (`Arrow::Variant::VariantBlob`)**: `[u32_le metadata_len][metadata][value]` packing/unpacking for storing Variant values inside Arrow `BinaryViewArray` columns.
- **Columnar Shredding & Zone-Map Pruning (`Arrow::Variant::VariantShredder`, `ShreddedVariantColumn`, `SubcolumnStats`)**: Automatic hot-key schema inference or explicit `ShreddedFieldSpec` shredding into off-GC Arrow arrays (`Int64`, `Float64`, `Utf8View`, `Boolean`) alongside a residual binary Variant column for 100% lossless reconstruction and min/max equality/range pruning (`can_prune_eq?`, `can_prune_range?`).

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  arrow-variant:
    github: arrow-cr/arrow-variant
    version: ~> 1.0.0
```

Then run `shards install`.

## Quick Example

```crystal
require "arrow-variant"

# 1. Encode JSON directly into framed Binary Variant blobs and navigate zero-copy
blob = Arrow::Variant::VariantEncoder.encode_json_blob(%({"user":{"id":42,"name":"alice"},"tags":["eng","db"]}))
ref = Arrow::Variant::VariantRef.from_blob(blob)

puts ref.get_path("$.user.id").try(&.as_i64)    # => 42
puts ref.get_path("$.user.name").try(&.as_str)  # => "alice"
puts ref.get_path("$.tags[1]").try(&.as_str)    # => "db"
puts ref.to_json                                # => {"tags":["eng","db"],"user":{"id":42,"name":"alice"}}

# 2. Shred a batch of Variant blobs into typed off-GC Arrow subcolumns with zone-map stats
blobs = [
  Arrow::Variant::VariantEncoder.encode_json_blob(%({"id":1,"region":"us","extra":true})),
  Arrow::Variant::VariantEncoder.encode_json_blob(%({"id":2,"region":"eu","note":"vip"})),
] of Bytes?

shredded = Arrow::Variant::VariantShredder.shred(blobs)
begin
  puts shredded.shredded_paths                    # => ["id", "region"]
  puts shredded.can_prune_eq?("id", 99_i64)       # => true (outside [1, 2])
  puts shredded.can_prune_range?("id", min: 5_i64) # => true
  puts shredded.reconstruct_json(1)               # => lossless JSON including unshredded "note"
ensure
  shredded.release
end
```

## Testing

```bash
crystal spec
```

## License

MIT
