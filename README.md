# arrow-variant

Pure-Crystal implementation of the Apache Parquet / Iceberg v3 Binary `Variant` v1 specification (`Arrow::Variant`):

- `Arrow::Variant::VariantMetadata`: Zero-copy v1 metadata dictionary with O(log N) binary search
- `Arrow::Variant::VariantEncoder` & `FastJsonEncoder`: Single-pass JSON and typed `VariantValue` binary encoder
- `Arrow::Variant::VariantRef`: Stack-allocated zero-copy object/array/path cursor and SWAR + Dragonbox JSON serializer
- `Arrow::Variant::VariantBlob`: Framed `[u32_le metadata_len][metadata][value]` container
- `Arrow::Variant::VariantShredder` & `ShreddedVariantColumn`: Auto-inferred and schema-driven columnar shredding into off-GC `Arrow` arrays with min/max zone-map pruning and lossless reconstruction
