# querious-variant

Pure-Crystal implementation of the **Parquet / Apache Iceberg v3 Binary `Variant`** specification, zero-copy `VariantRef` cursor, columnar subcolumn shredding with min/max zone-map pruning, and vectorized SQL Variant UDFs for [Querious](https://github.com/querious-cr/querious).

## Features

- **Parquet / Iceberg v3 Binary `Variant` Spec**:
  - `VariantMetadata`: version-1 binary dictionary with variable-width 1/2/3/4-byte little-endian offsets and `sorted_strings` flag enabling zero-allocation $O(\log N)$ binary search by field name.
  - `VariantEncoder` & `VariantValue`: encodes JSON and typed Crystal values (`Nil`, `Bool`, `Int8/16/32/64`, `Float32/64`, `Decimal4/8/16`, `Date`, `Timestamp`, `TimestampNTZ`, `Binary`, short strings `<= 63` bytes via `basic_type=1`, long strings, lexicographically sorted `Object`s, and `Array`s) into `{metadata, value}` or framed `VariantBlob` bytes.
- **Zero-Copy `VariantRef`**: Stack-allocated cursor supporting $O(\log N)$ object field lookup without parsing sibling fields, $O(1)$ array indexing, JSONPath navigation (`$.a.b[0].c`), sub-variant extraction (`to_blob`), and canonical JSON serialization.
- **Columnar Shredding (`VariantShredder` & `ShreddedVariantColumn`)**: Schema-guided or auto-inferred hot-key shredding into typed off-GC `Querious::Columnar` subcolumns (`Int64Array`, `Float64Array`, `Utf8ViewArray`, `BooleanArray`) + lossless residual `BinaryViewArray`, per-subcolumn min/max zone-map pruning (`can_prune_eq?`, `can_prune_range?`), and strict `MemoryPool` accounting.
- **Vectorized SQL UDFs (`VariantFunctions.register_all`)**: `to_variant`, `variant_get`, `variant_get_str`, `variant_get_int`, `variant_get_float`, `variant_get_bool`, `variant_type`, `variant_to_json`, `is_variant_null`.

## Usage

```crystal
require "querious-variant"

blob = Querious::Variant::VariantEncoder.encode_json_blob(%({"user":{"id":42,"name":"alice"}}))
ref = Querious::Variant::VariantRef.from_blob(blob)
puts ref.get_path("$.user.name").not_nil!.as_str # => "alice"

Querious::Variant::VariantFunctions.register_all(session)
batches = session.collect(session.sql("SELECT variant_get_int(to_variant(raw_json), '$.user.id') FROM events"))
```

## License

MIT
