# arrow-variant

Pure-Crystal implementation of the Apache Parquet / Apache Iceberg v3 Binary `Variant` v1 specification (`Arrow::Variant`) with zero-copy navigation, fast JSON encoding/serialization, and lossless columnar subcolumn shredding.

Part of the [arrow-cr](https://github.com/arrow-cr) workspace.

## Features

- **Spec-Compliant Binary Variant v1 Metadata (`Arrow::Variant::VariantMetadata`)**: Zero-copy field dictionary over raw `Bytes` with O(log N) binary search when sorted, variable-width 1–4 byte offsets, and `build` / `build_presorted` builders.
- **Single-Pass Binary Encoding (`Arrow::Variant::VariantEncoder` & `FastJsonEncoder`)**: Direct UTF-8 JSON-to-Variant encoding without `JSON::Any` DOM allocation, plus typed `VariantValue` encoding for `Int8`–`Int64`, `Float32`/`Float64`, `VariantDecimal` (Decimal4/8/16), `VariantDate`, `VariantTimestamp`, `VariantTimestampNTZ`, `VariantTime`, `VariantTimestampNanos`, `VariantTimestampNTZNanos`, `UUID`, `Binary`, short/long `String`, `Array`, and `Object`.
- **Zero-Copy Navigation & Fast JSON Output (`Arrow::Variant::VariantRef`)**: Stack-allocated cursor with O(log N) object field lookup (`#get`), O(1) array indexing (`#get_index`), JSONPath navigation (`#get_path`), and SWAR + Dragonbox direct JSON serialization (`#to_json`).
- **Self-Contained Framing (`Arrow::Variant::VariantBlob`)**: `[u32_le metadata_len][metadata][value]` packing/unpacking for storing Variant values inside Arrow `BinaryViewArray` columns.
- **Parquet Variant Shredding (`Arrow::Variant::VariantColumn`, `ShreddingSchema`)**: A column in the `metadata`/`value`/`typed_value` struct layout of the [Parquet Variant Shredding specification](https://github.com/apache/parquet-format/blob/master/VariantShredding.md) and of the `arrow.parquet.variant` extension type. Shreds objects, arrays, and every primitive type, partially where values differ, and puts the values together again. Checked against the `shredded_variant` cases of apache/parquet-testing, Apache Spark, and DuckDB.
- **In-memory Subcolumns & Zone-Map Pruning (`Arrow::Variant::VariantShredder`, `ShreddedVariantColumn`, `SubcolumnStats`)**: Hot-key inference or explicit `ShreddedFieldSpec` paths, extracted into `Int64`, `Float64`, `Utf8View` and `Boolean` arrays next to a residual binary column, with min/max equality/range pruning (`can_prune_eq?`, `can_prune_range?`). This layout is private to this shard; use `VariantColumn` for data that leaves the process.

## Limits

- Malformed Variant bytes raise `Arrow::Variant::VariantError`. This includes values nested deeper than `VariantRef::MAX_DEPTH` (1,000 levels) and containers whose children overlap.
- A value put together from shredded columns may take at most 2 GiB.
- JSON integers beyond `Int64` become Decimal16 up to 38 digits. Numbers that do not fit `Float64`, such as `1e400`, raise `VariantError`.
- `VariantShredder` addresses fields by dotted paths, so object keys that are empty or contain `.` stay in its residual column. `ShreddingSchema` has no such limit.
- A column that stores times of day as plain `Int64` or UUIDs as `BinaryView` does not say what they are: pass the `ShreddingSchema` to `VariantColumn.new` to read it. `VariantColumn` itself writes neither.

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

shredded = Arrow::Variant::VariantShredder.shred(blobs, min_presence_ratio: 1.0) # paths that every row has
begin
  puts shredded.shredded_paths                    # => ["id", "region"]
  puts shredded.can_prune_eq?("id", 99_i64)       # => true (outside [1, 2])
  puts shredded.can_prune_range?("id", min: 5_i64) # => true
  puts shredded.reconstruct_json(1)               # => lossless JSON including unshredded "note"
ensure
  shredded.release
end
```

## Shredding for Parquet

```crystal
require "arrow-variant"

alias Variant = Arrow::Variant
alias Schema = Arrow::Variant::ShreddingSchema

column = Variant::VariantColumn.from_json([
  %({"id":1,"tags":["a","b"],"note":"x"}),
  %({"id":"unknown","tags":[]}),
  nil,
])

# Choose the typed columns yourself, or let the values decide with column.infer_schema.
schema = Schema.object({
  "id"   => Schema.int64,
  "tags" => Schema.array(Schema.string),
})
shredded = column.shred(schema)

shredded.storage                          # the StructArray<metadata, value, typed_value>
shredded.field("event")                   # its Field, tagged as arrow.parquet.variant
shredded.typed_value("id")                # Int64Array [1, nil, nil]
shredded.fully_typed?("id")               # => false: "unknown" is in the binary column
shredded[0].try(&.to_json)                # => {"id":1,"note":"x","tags":["a","b"]}

# Read a shredded struct that came from elsewhere.
again = Variant::VariantColumn.over(shredded.storage)
again.each { |ref| puts ref.try(&.to_json) }

{again, shredded, column}.each(&.release)
```

Whole numbers and decimals are one logical type in the specification. An `int64` column therefore takes `Int8` to `Int64` and whole decimals, and gives them back as `Int64`. Pass `exact_types: true` to shred only the values whose type matches exactly.

Reading follows the specification: a value in both `value` and `typed_value` raises `VariantError` unless it is a partially shredded object, a missing required value is a Variant null, and a field that is both shredded and in `value` takes its shredded value.

### Storage types

`ShreddingSchema#storage_type` is the exact Arrow type of a column, for a writer such as `arrow-parquet` to rely on:

- The column is a struct of a required `metadata`, an optional `value`, and an optional `typed_value` if anything is shredded. `metadata` and `value` are `BinaryView`.
- Every field of a shredded object, and the `element` of a shredded array, is a required struct of an optional `value` and `typed_value`. In a missing field, both are null.

| `ShreddingSchema` | `typed_value` in Arrow | in Parquet |
| --- | --- | --- |
| `boolean`, `int8`, `int16`, `int32`, `int64` | `Boolean`, `Int8`, `Int16`, `Int32`, `Int64` | `BOOLEAN`, `INT32` as `INT(8)`/`INT(16)`, `INT32`, `INT64` |
| `float32`, `float64` | `Float32`, `Float64` | `FLOAT`, `DOUBLE` |
| `decimal(p, s)` | `Decimal128(p, s)` | `DECIMAL(p, s)`: `INT32` to 9 digits, `INT64` to 18, else a byte array |
| `date` | `Date32` | `DATE` |
| `time` | `Time64(us)` | `TIME(isAdjustedToUTC=false, MICROS)` |
| `timestamp`, `timestamp_nanos` | `Timestamp(us, UTC)`, `Timestamp(ns, UTC)` | `TIMESTAMP(isAdjustedToUTC=true, …)` |
| `timestamp_ntz`, `timestamp_ntz_nanos` | `Timestamp(us)`, `Timestamp(ns)` | `TIMESTAMP(isAdjustedToUTC=false, …)` |
| `string`, `binary` | `Utf8View`, `BinaryView` | `STRING`, `BYTE_ARRAY` |
| `uuid` | `FixedSizeBinary(16)`, in a field tagged as `arrow.uuid` | `UUID` |
| `array`, `object` | `List`, `Struct` of the structs above | `LIST`, group |

Columns from elsewhere may also use `Decimal32`, `Decimal64`, `ListView`, `FixedSizeList`, and dictionary or run-end encoding. A `typed_value` of a type that the specification does not have, such as an unsigned integer or `FixedSizeBinary(4)`, raises `VariantError`. `ShreddingSchema.from_data_type`, which turns a type that you would like into a schema, is more generous: it takes `Float16` as `float32`, `Date64` as `date`, times of any unit as `time`, `Decimal256` up to 38 digits as `decimal`, and binary of other fixed sizes as `binary`.

### Moving from `VariantShredder`

`VariantShredder` keeps working as before. To move data to the standard layout:

| `VariantShredder` | `VariantColumn` |
| --- | --- |
| `VariantShredder.shred(blobs, specs)` | `VariantColumn.from_blobs(blobs).shred(ShreddingSchema.from_specs(specs))` |
| `VariantShredder.infer_schema(blobs)` | `VariantColumn.from_blobs(blobs).infer_schema` |
| an existing `ShreddedVariantColumn` | `VariantColumn.from_shredded(shredded)` |
| `get_path_column("user.id")` | `typed_value("user", "id")` |
| `reconstruct_json(row)`, `reconstruct_blob(row)` | `column[row].try(&.to_json)`, `column.blob(row)` |
| `can_prune_eq?`, `can_prune_range?` | statistics of the typed column where `fully_typed?` holds |

## Testing

```bash
crystal spec
crystal spec --release -Darrow_gc_stress # finds buffers used after they were garbage-collected
```

## License

MIT
