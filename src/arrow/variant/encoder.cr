require "json"
require "uuid"
require "./metadata"

module Arrow
  module Variant
    # 2-bit basic type stored in bits 0..1 of every Variant value header byte.
    enum BasicType : UInt8
      Primitive   = 0
      ShortString = 1
      Object      = 2
      Array       = 3
    end

    # 6-bit primitive type ID stored in bits 2..7 when `BasicType::Primitive`.
    enum PrimitiveType : UInt8
      Null         =  0
      BooleanTrue  =  1
      BooleanFalse =  2
      Int8         =  3
      Int16        =  4
      Int32        =  5
      Int64        =  6
      Double       =  7
      Decimal4     =  8
      Decimal8     =  9
      Decimal16    = 10
      Date         = 11
      Timestamp    = 12
      TimestampNTZ = 13
      Float        = 14
      Binary       = 15
      String       = 16
      # Time of day without a time zone, in microseconds.
      Time = 17
      # UTC timestamp in nanoseconds.
      TimestampNanos = 18
      # Timezone-naive timestamp in nanoseconds.
      TimestampNTZNanos = 19
      # 16-byte big-endian UUID.
      UUID = 20
    end

    # High-level logical type returned by `VariantRef#type`.
    #
    # ```
    # meta, val = Arrow::Variant::VariantEncoder.encode(42_i64)
    # ref = Arrow::Variant::VariantRef.new(meta, val)
    # puts ref.type           # => Arrow::Variant::VariantType::Int8
    # puts ref.type.type_name # => "int"
    # ```
    enum VariantType : UInt8
      Null
      Boolean
      Int8
      Int16
      Int32
      Int64
      Float32
      Float64
      Decimal
      Date
      Timestamp
      TimestampNTZ
      Binary
      String
      Object
      Array
      Time
      TimestampNanos
      TimestampNTZNanos
      UUID

      # Returns a simplified type category name (such as `"null"`, `"boolean"`,
      # `"int"`, `"float"`, `"decimal"`, `"date"`, `"time"`, `"timestamp"`,
      # `"binary"`, `"uuid"`, `"string"`, `"object"`, or `"array"`).
      def type_name : ::String
        case self
        when Null                      then "null"
        when Boolean                   then "boolean"
        when Int8, Int16, Int32, Int64 then "int"
        when Float32, Float64          then "float"
        when Decimal                   then "decimal"
        when Date                      then "date"
        when Timestamp, TimestampNTZ   then "timestamp"
        when Binary                    then "binary"
        when String                    then "string"
        when Object                    then "object"
        when Array                     then "array"
        when Time                      then "time"
        when UUID                      then "uuid"
        when TimestampNanos            then "timestamp"
        when TimestampNTZNanos         then "timestamp"
        else                                "unknown"
        end
      end
    end

    # Exact fixed-point decimal value for Variant Decimal4/Decimal8/Decimal16.
    #
    # Represents the exact value `unscaled * 10^(-scale)` with `0 <= scale <= 38`.
    #
    # ```
    # dec = Arrow::Variant::VariantDecimal.new(12345_i128, 2_u8)
    # puts dec.to_s   # => "123.45"
    # puts dec.to_f64 # => 123.45
    # ```
    struct VariantDecimal
      # Signed unscaled integer significand.
      getter unscaled : Int128
      # Number of base-10 fractional digits (`0..38`).
      getter scale : UInt8

      # Creates a `VariantDecimal` with the given `unscaled` integer and decimal `scale`.
      #
      # Raises `ArgumentError` if `scale > 38`.
      def initialize(@unscaled : Int128, @scale : UInt8)
        raise ArgumentError.new("Decimal scale must be <= 38, got #{@scale}") if @scale > 38_u8
      end

      # Converts this fixed-point decimal to an approximate `Float64`.
      def to_f64 : Float64
        @unscaled.to_f64 / (10.0 ** @scale.to_i32)
      end

      # Formats this decimal in exact base-10 notation to `io`.
      def to_s(io : IO) : Nil
        if @scale == 0_u8
          io << @unscaled
          return
        end
        neg = @unscaled < 0
        abs_str = (neg ? 0_u128 &- @unscaled.to_u128! : @unscaled.to_u128!).to_s
        io << '-' if neg
        sc = @scale.to_i32
        if abs_str.size <= sc
          io << "0."
          (sc - abs_str.size).times { io << '0' }
          io << abs_str
        else
          split = abs_str.size - sc
          io << abs_str[0, split] << '.' << abs_str[split..]
        end
      end
    end

    # Calendar date stored as signed `Int32` days since `1970-01-01`.
    #
    # ```
    # date = Arrow::Variant::VariantDate.new(19_723)
    # puts date.to_s # => "2024-01-01"
    # ```
    struct VariantDate
      # Signed number of days since the Unix epoch (`1970-01-01`).
      getter days_since_epoch : Int32

      # Creates a `VariantDate` from signed `days_since_epoch`.
      def initialize(@days_since_epoch : Int32)
      end

      # Converts a `Time` value into a `VariantDate` by truncating to whole UTC days.
      def self.from_time(t : Time) : VariantDate
        new((t.to_unix // 86_400_i64).to_i32)
      end

      # Converts this calendar date to a UTC `Time` at `00:00:00`.
      def to_time : Time
        Time.unix(@days_since_epoch.to_i64 * 86_400_i64)
      rescue ArgumentError
        raise VariantError.new("Variant date #{@days_since_epoch} is outside the years 1 to 9999")
      end

      # Formats this date as ISO-8601 `YYYY-MM-DD` to `io`.
      def to_s(io : IO) : Nil
        to_time.to_s(io, "%Y-%m-%d")
      end
    end

    # UTC timestamp stored as signed `Int64` microseconds since the Unix epoch.
    #
    # ```
    # ts = Arrow::Variant::VariantTimestamp.from_time(Time.utc(2025, 6, 15, 12, 30, 45))
    # puts ts.to_time.to_unix
    # ```
    struct VariantTimestamp
      # Signed microseconds since `1970-01-01T00:00:00Z`.
      getter micros : Int64

      # Creates a `VariantTimestamp` from signed microseconds since the Unix epoch.
      def initialize(@micros : Int64)
      end

      # Creates a `VariantTimestamp` from a `Time` (truncating sub-microsecond precision).
      def self.from_time(t : Time) : VariantTimestamp
        new(t.to_unix * 1_000_000_i64 + (t.nanosecond // 1_000))
      end

      # Converts this timestamp into a UTC `Time` with microsecond precision.
      def to_time : Time
        secs = @micros.tdiv(1_000_000_i64)
        rem_us = @micros - secs * 1_000_000_i64
        if rem_us < 0
          secs -= 1_i64
          rem_us += 1_000_000_i64
        end
        Time.unix(secs) + rem_us.microseconds
      rescue ArgumentError
        raise VariantError.new("Variant timestamp #{@micros} is outside the years 1 to 9999")
      end

      # Formats this timestamp as RFC 3339 with 6 fractional digits to `io`.
      def to_s(io : IO) : Nil
        to_time.to_rfc3339(io, fraction_digits: 6)
      end
    end

    # Timezone-naive timestamp stored as signed `Int64` microseconds since `1970-01-01 00:00:00`.
    #
    # ```
    # ntz = Arrow::Variant::VariantTimestampNTZ.from_time(Time.utc(2025, 6, 15, 12, 30, 45))
    # puts ntz.to_s # => "2025-06-15T12:30:45.000000"
    # ```
    struct VariantTimestampNTZ
      # Signed microseconds since `1970-01-01 00:00:00` (without timezone offset).
      getter micros : Int64

      # Creates a `VariantTimestampNTZ` from signed microseconds.
      def initialize(@micros : Int64)
      end

      # Creates a `VariantTimestampNTZ` from a `Time` (truncating sub-microsecond precision).
      def self.from_time(t : Time) : VariantTimestampNTZ
        new(t.to_unix * 1_000_000_i64 + (t.nanosecond // 1_000))
      end

      # Converts this naive timestamp to a `Time` value with microsecond precision.
      def to_time : Time
        VariantTimestamp.new(@micros).to_time
      end

      # Formats this naive timestamp as `YYYY-MM-DDTHH:MM:SS.ffffff` to `io`.
      def to_s(io : IO) : Nil
        to_time.to_s(io, "%Y-%m-%dT%H:%M:%S.%6N")
      end
    end

    # Time of day without a time zone, in microseconds since midnight.
    #
    # ```
    # puts Arrow::Variant::VariantTime.new(45_296_789_012).to_s # => "12:34:56.789012"
    # ```
    struct VariantTime
      # Microseconds since midnight.
      getter micros : Int64

      # Creates a `VariantTime` from microseconds since midnight.
      #
      # Raises `VariantError` unless `micros` lies within one day.
      def initialize(@micros : Int64)
        unless 0 <= @micros < 86_400_000_000_i64
          raise VariantError.new("Variant time #{@micros} is outside one day")
        end
      end

      # Formats this time as `HH:MM:SS.ffffff` to `io`.
      def to_s(io : IO) : Nil
        seconds, micros = @micros.divmod(1_000_000_i64)
        io.printf("%02d:%02d:%02d.%06d", seconds // 3600, seconds // 60 % 60, seconds % 60, micros)
      end
    end

    # UTC timestamp stored as signed `Int64` nanoseconds since the Unix epoch.
    #
    # ```
    # puts Arrow::Variant::VariantTimestampNanos.new(1_i64).to_s # => "1970-01-01T00:00:00.000000001Z"
    # ```
    struct VariantTimestampNanos
      # Signed nanoseconds since `1970-01-01T00:00:00Z`.
      getter nanos : Int64

      # Creates a `VariantTimestampNanos` from signed nanoseconds since the Unix epoch.
      def initialize(@nanos : Int64)
      end

      # Converts this timestamp into a UTC `Time`.
      def to_time : Time
        seconds, nanos = @nanos.divmod(1_000_000_000_i64)
        Time.unix(seconds) + nanos.nanoseconds
      end

      # Formats this timestamp as RFC 3339 with 9 fractional digits to `io`.
      def to_s(io : IO) : Nil
        to_time.to_rfc3339(io, fraction_digits: 9)
      end
    end

    # Timezone-naive timestamp stored as signed `Int64` nanoseconds since `1970-01-01 00:00:00`.
    #
    # ```
    # puts Arrow::Variant::VariantTimestampNTZNanos.new(1_i64).to_s # => "1970-01-01T00:00:00.000000001"
    # ```
    struct VariantTimestampNTZNanos
      # Signed nanoseconds since `1970-01-01 00:00:00` (without timezone offset).
      getter nanos : Int64

      # Creates a `VariantTimestampNTZNanos` from signed nanoseconds.
      def initialize(@nanos : Int64)
      end

      # Converts this naive timestamp to a `Time` value.
      def to_time : Time
        VariantTimestampNanos.new(@nanos).to_time
      end

      # Formats this naive timestamp as `YYYY-MM-DDTHH:MM:SS.fffffffff` to `io`.
      def to_s(io : IO) : Nil
        to_time.to_s(io, "%Y-%m-%dT%H:%M:%S.%9N")
      end
    end

    # Recursive Crystal value representation for building rich typed Variant payloads.
    #
    # ```
    # val = Arrow::Variant::VariantValue.new({
    #   "id"    => Arrow::Variant::VariantValue.new(42_i64),
    #   "price" => Arrow::Variant::VariantValue.new(Arrow::Variant::VariantDecimal.new(1999_i128, 2_u8)),
    # })
    # blob = Arrow::Variant::VariantEncoder.encode_blob(val)
    # puts Arrow::Variant::VariantRef.from_blob(blob).to_json # => {"id":42,"price":19.99}
    # ```
    struct VariantValue
      # Union of all Crystal primitive, temporal, decimal, binary, array, and
      # object types representable by a `VariantValue`.
      alias Raw = Nil | Bool | Int8 | Int16 | Int32 | Int64 | Float32 | Float64 |
                  String | Bytes | Time | VariantDate | VariantTimestamp |
                  VariantTimestampNTZ | VariantDecimal |
                  VariantTime | VariantTimestampNanos | VariantTimestampNTZNanos | ::UUID |
                  Array(VariantValue) | Hash(String, VariantValue)

      # Underlying Crystal value wrapped by this `VariantValue`.
      getter raw : Raw

      # Wraps a raw Crystal value in a `VariantValue`.
      def initialize(@raw : Raw)
      end

      # Wraps a `Float16` as the `Float32` of the same value, as Variant has no narrower type.
      def initialize(value : Float16)
        @raw = value.to_f32
      end

      # Recursively converts a `JSON::Any` tree into a `VariantValue`.
      def self.from_json_any(any : JSON::Any) : VariantValue
        case r = any.raw
        when Nil     then new(nil)
        when Bool    then new(r)
        when Int64   then new(r)
        when Float64 then new(r)
        when String  then new(r)
        when Array(JSON::Any)
          new(r.map { |el| from_json_any(el) })
        when Hash(String, JSON::Any)
          h = Hash(String, VariantValue).new(initial_capacity: r.size)
          r.each { |k, v| h[k] = from_json_any(v) }
          new(h)
        else
          new(nil)
        end
      end

      # Parses a JSON string into a `VariantValue` tree.
      def self.from_json(json_str : String) : VariantValue
        from_json_any(JSON.parse(json_str))
      end
    end

    # Self-contained framed binary container `[u32_le metadata_len][metadata][value]`
    # for storing a Variant in a single Arrow `BinaryViewArray` column or passing
    # through SQL UDFs with O(1) zero-copy split into `{metadata, value}`.
    #
    # ```
    # meta, val = Arrow::Variant::VariantEncoder.encode_json(%({"ok":true}))
    # blob = Arrow::Variant::VariantBlob.pack(meta, val)
    # unpacked_meta, unpacked_val = Arrow::Variant::VariantBlob.unpack(blob)
    # puts Arrow::Variant::VariantRef.new(unpacked_meta, unpacked_val).get("ok").try(&.as_bool) # => true
    # ```
    module VariantBlob
      extend self

      # Packs `metadata` and `value` into a length-prefixed binary blob.
      def pack(metadata : Bytes, value : Bytes) : Bytes
        buf = Bytes.new(4 + metadata.size + value.size)
        IO::ByteFormat::LittleEndian.encode(metadata.size.to_u32, buf[0, 4])
        metadata.copy_to(buf + 4) unless metadata.empty?
        value.copy_to(buf + 4 + metadata.size) unless value.empty?
        buf
      end

      # Unpacks a framed `VariantBlob` into zero-copy `{metadata, value}` slices.
      def unpack(blob : Bytes) : {Bytes, Bytes}
        if blob.size < 4
          raise VariantError.new("Truncated VariantBlob: expected >= 4 bytes, got #{blob.size}")
        end
        meta_len = BinaryUtil.read_uint_le(blob, 0, 4).to_i32
        if meta_len < 3 || meta_len > blob.size - 4
          raise VariantError.new("Corrupt VariantBlob metadata length: #{meta_len} (blob size #{blob.size})")
        end
        meta = blob[4, meta_len]
        val = blob[4 + meta_len, blob.size - 4 - meta_len]
        {meta, val}
      end
    end

    # Encodes JSON strings, `JSON::Any`, or typed `VariantValue` / Crystal primitives
    # into spec-compliant Parquet / Iceberg v3 Binary Variant `{metadata : Bytes, value : Bytes}`
    # pairs or self-contained framed `VariantBlob` bytes.
    #
    # ```
    # meta, val = Arrow::Variant::VariantEncoder.encode_json(%({"score":98.5,"ok":true}))
    # ref = Arrow::Variant::VariantRef.new(meta, val)
    # puts ref.get("score").try(&.as_f64) # => 98.5
    # ```
    module VariantEncoder
      extend self

      # Maximum UTF-8 byte length (`63`) encoded inline as `BasicType::ShortString`.
      # Longer strings are encoded as `PrimitiveType::String` with a 4-byte length prefix.
      SHORT_STRING_MAX_BYTES = 63

      private MAX_DECIMAL4  =                                        999_999_999_i128
      private MAX_DECIMAL8  =                            999_999_999_999_999_999_i128
      private MAX_DECIMAL16 = 99_999_999_999_999_999_999_999_999_999_999_999_999_i128

      # Encodes a JSON string directly from UTF-8 bytes into `{metadata, value}`
      # binary buffers without allocating a `JSON::Any` DOM.
      def encode_json(json_str : String) : {Bytes, Bytes}
        encode_json(json_str.to_slice)
      end

      # Encodes raw UTF-8 JSON bytes directly into `{metadata, value}` binary buffers.
      def encode_json(json_bytes : Bytes) : {Bytes, Bytes}
        FastJsonEncoder.encode(json_bytes)
      end

      # Encodes a JSON string into a self-contained framed `VariantBlob`.
      def encode_json_blob(json_str : String) : Bytes
        meta, val = encode_json(json_str)
        VariantBlob.pack(meta, val)
      end

      # Encodes raw UTF-8 JSON bytes into a self-contained framed `VariantBlob`.
      def encode_json_blob(json_bytes : Bytes) : Bytes
        meta, val = encode_json(json_bytes)
        VariantBlob.pack(meta, val)
      end

      # Encodes a `JSON::Any` into `{metadata, value}` binary buffers.
      def encode_json_any(any : JSON::Any) : {Bytes, Bytes}
        keys = Set(String).new
        collect_json_keys(any, keys)
        metadata, field_ids = build_metadata_and_map(keys)
        io = IO::Memory.new
        encode_json_value(any, field_ids, io)
        {metadata.bytes, io.to_slice}
      end

      # Encodes a `JSON::Any` into a self-contained framed `VariantBlob`.
      def encode_json_any_blob(any : JSON::Any) : Bytes
        meta, val = encode_json_any(any)
        VariantBlob.pack(meta, val)
      end

      # Encodes a typed `VariantValue` (supporting Int8/16/32/64, Float32/64,
      # Decimal, Date, Timestamp/NTZ, Binary, Short/Long String, Object, Array)
      # into `{metadata, value}` binary buffers.
      def encode(value : VariantValue) : {Bytes, Bytes}
        keys = Set(String).new
        collect_value_keys(value, keys)
        metadata, field_ids = build_metadata_and_map(keys)
        io = IO::Memory.new
        encode_variant_value(value, field_ids, io)
        {metadata.bytes, io.to_slice}
      end

      # Convenience overload accepting raw Crystal primitives directly.
      def encode(raw : VariantValue::Raw) : {Bytes, Bytes}
        encode(VariantValue.new(raw))
      end

      # Encodes a typed `VariantValue` into a self-contained framed `VariantBlob`.
      def encode_blob(value : VariantValue) : Bytes
        meta, val = encode(value)
        VariantBlob.pack(meta, val)
      end

      # Convenience overload accepting raw Crystal primitives directly and returning
      # a self-contained framed `VariantBlob`.
      def encode_blob(raw : VariantValue::Raw) : Bytes
        encode_blob(VariantValue.new(raw))
      end

      # Encodes a `VariantValue` using a pre-built shared `VariantMetadata` dictionary
      # (useful for columnar batch encoding where all rows share one metadata buffer).
      #
      # ```
      # meta = Arrow::Variant::VariantMetadata.build(["id", "name"])
      # row = Arrow::Variant::VariantValue.new({
      #   "id"   => Arrow::Variant::VariantValue.new(1_i64),
      #   "name" => Arrow::Variant::VariantValue.new("ada"),
      # })
      # val_bytes = Arrow::Variant::VariantEncoder.encode_with_metadata(row, meta)
      # puts Arrow::Variant::VariantRef.new(meta, val_bytes).get("name").try(&.as_str) # => "ada"
      # ```
      def encode_with_metadata(value : VariantValue, metadata : VariantMetadata) : Bytes
        io = IO::Memory.new
        encode_variant_value_with_meta(value, metadata, io)
        io.to_slice
      end

      private def build_metadata_and_map(keys : Set(String)) : {VariantMetadata, Hash(String, Int32)}
        if keys.empty?
          return {VariantMetadata.empty, {} of String => Int32}
        end
        sorted_keys = keys.to_a
        sorted_keys.sort! { |a, b| BinaryUtil.compare_bytes(a.to_slice, b.to_slice) }
        meta = VariantMetadata.build_presorted(sorted_keys)
        map = Hash(String, Int32).new(initial_capacity: sorted_keys.size)
        sorted_keys.each_with_index { |k, i| map[k] = i }
        {meta, map}
      end

      private def collect_json_keys(any : JSON::Any, keys : Set(String)) : Nil
        case r = any.raw
        when Hash(String, JSON::Any)
          r.each do |k, v|
            keys.add(k)
            collect_json_keys(v, keys)
          end
        when Array(JSON::Any)
          r.each { |el| collect_json_keys(el, keys) }
        end
      end

      private def collect_value_keys(val : VariantValue, keys : Set(String)) : Nil
        case r = val.raw
        when Hash(String, VariantValue)
          r.each do |k, v|
            keys.add(k)
            collect_value_keys(v, keys)
          end
        when Array(VariantValue)
          r.each { |el| collect_value_keys(el, keys) }
        end
      end

      private def encode_json_value(any : JSON::Any, field_ids : Hash(String, Int32), io : IO) : Nil
        case r = any.raw
        when Nil
          write_primitive_header(io, PrimitiveType::Null)
        when Bool
          write_primitive_header(io, r ? PrimitiveType::BooleanTrue : PrimitiveType::BooleanFalse)
        when Int64
          write_compact_int(io, r)
        when Float64
          write_float64(io, r)
        when String
          write_string(io, r)
        when Array(JSON::Any)
          encoded = Array(Bytes).new(r.size)
          r.each do |el|
            child_io = IO::Memory.new
            encode_json_value(el, field_ids, child_io)
            encoded << child_io.to_slice
          end
          write_array_payload(io, encoded)
        when Hash(String, JSON::Any)
          entries = Array({Int32, Bytes}).new(r.size)
          r.each do |k, v|
            fid = field_ids[k]
            child_io = IO::Memory.new
            encode_json_value(v, field_ids, child_io)
            entries << {fid, child_io.to_slice}
          end
          # Spec requirement: fields ordered lexicographically by field name (= ascending fid)
          entries.sort_by!(&.[0])
          write_object_payload(io, entries)
        else
          write_primitive_header(io, PrimitiveType::Null)
        end
      end

      private def encode_variant_value(val : VariantValue, field_ids : Hash(String, Int32), io : IO) : Nil
        case r = val.raw
        when Nil
          write_primitive_header(io, PrimitiveType::Null)
        when Bool
          write_primitive_header(io, r ? PrimitiveType::BooleanTrue : PrimitiveType::BooleanFalse)
        when Int8
          write_primitive_header(io, PrimitiveType::Int8)
          io.write_byte(r.to_u8!)
        when Int16
          write_primitive_header(io, PrimitiveType::Int16)
          write_le(io, r)
        when Int32
          write_primitive_header(io, PrimitiveType::Int32)
          write_le(io, r)
        when Int64
          write_compact_int(io, r)
        when Float32
          write_primitive_header(io, PrimitiveType::Float)
          write_le(io, r)
        when Float64
          write_float64(io, r)
        when String
          write_string(io, r)
        when Bytes
          write_primitive_header(io, PrimitiveType::Binary)
          write_le(io, r.size.to_u32)
          io.write(r)
        when Time
          write_primitive_header(io, PrimitiveType::Timestamp)
          write_le(io, VariantTimestamp.from_time(r).micros)
        when VariantDate
          write_primitive_header(io, PrimitiveType::Date)
          write_le(io, r.days_since_epoch)
        when VariantTimestamp
          write_primitive_header(io, PrimitiveType::Timestamp)
          write_le(io, r.micros)
        when VariantTimestampNTZ
          write_primitive_header(io, PrimitiveType::TimestampNTZ)
          write_le(io, r.micros)
        when VariantDecimal
          write_decimal(io, r)
        when VariantTime
          write_primitive_header(io, PrimitiveType::Time)
          write_le(io, r.micros)
        when VariantTimestampNanos
          write_primitive_header(io, PrimitiveType::TimestampNanos)
          write_le(io, r.nanos)
        when VariantTimestampNTZNanos
          write_primitive_header(io, PrimitiveType::TimestampNTZNanos)
          write_le(io, r.nanos)
        when ::UUID
          write_primitive_header(io, PrimitiveType::UUID)
          io.write(r.bytes.to_slice)
        when Array(VariantValue)
          encoded = Array(Bytes).new(r.size)
          r.each do |el|
            child_io = IO::Memory.new
            encode_variant_value(el, field_ids, child_io)
            encoded << child_io.to_slice
          end
          write_array_payload(io, encoded)
        when Hash(String, VariantValue)
          entries = Array({Int32, Bytes}).new(r.size)
          r.each do |k, v|
            fid = field_ids[k]
            child_io = IO::Memory.new
            encode_variant_value(v, field_ids, child_io)
            entries << {fid, child_io.to_slice}
          end
          entries.sort_by!(&.[0])
          write_object_payload(io, entries)
        end
      end

      private def encode_variant_value_with_meta(val : VariantValue, meta : VariantMetadata, io : IO) : Nil
        case r = val.raw
        when Array(VariantValue)
          encoded = Array(Bytes).new(r.size)
          r.each do |el|
            child_io = IO::Memory.new
            encode_variant_value_with_meta(el, meta, child_io)
            encoded << child_io.to_slice
          end
          write_array_payload(io, encoded)
        when Hash(String, VariantValue)
          entries = Array({Int32, Bytes}).new(r.size)
          r.each do |k, v|
            fid = meta.find_field_id(k) || raise VariantError.new("Key #{k.inspect} missing from shared VariantMetadata")
            child_io = IO::Memory.new
            encode_variant_value_with_meta(v, meta, child_io)
            entries << {fid, child_io.to_slice}
          end
          if meta.sorted_strings?
            entries.sort_by!(&.[0])
          else
            entries.sort! { |a, b| BinaryUtil.compare_bytes(meta.field_name_bytes(a[0]), meta.field_name_bytes(b[0])) }
          end
          write_object_payload(io, entries)
        else
          encode_variant_value(val, {} of String => Int32, io)
        end
      end

      @[AlwaysInline]
      private def write_primitive_header(io : IO, ptype : PrimitiveType) : Nil
        io.write_byte((ptype.value << 2) | BasicType::Primitive.value)
      end

      @[AlwaysInline]
      private def write_compact_int(io : IO, v : Int64) : Nil
        if v >= Int8::MIN && v <= Int8::MAX
          write_primitive_header(io, PrimitiveType::Int8)
          io.write_byte(v.to_i8.to_u8!)
        elsif v >= Int16::MIN && v <= Int16::MAX
          write_primitive_header(io, PrimitiveType::Int16)
          write_le(io, v.to_i16)
        elsif v >= Int32::MIN && v <= Int32::MAX
          write_primitive_header(io, PrimitiveType::Int32)
          write_le(io, v.to_i32)
        else
          write_primitive_header(io, PrimitiveType::Int64)
          write_le(io, v)
        end
      end

      @[AlwaysInline]
      private def write_float64(io : IO, v : Float64) : Nil
        write_primitive_header(io, PrimitiveType::Double)
        write_le(io, v)
      end

      @[AlwaysInline]
      private def write_string(io : IO, s : String) : Nil
        slice = s.to_slice
        len = slice.size
        if len <= SHORT_STRING_MAX_BYTES
          io.write_byte(((len.to_u8) << 2) | BasicType::ShortString.value)
          io.write(slice) unless len == 0
        else
          write_primitive_header(io, PrimitiveType::String)
          write_le(io, len.to_u32)
          io.write(slice)
        end
      end

      private def write_decimal(io : IO, dec : VariantDecimal) : Nil
        u = dec.unscaled
        # The width is bounded by decimal precision (9, 18, or 38 digits), not by the integer range.
        if dec.scale <= 9_u8 && -MAX_DECIMAL4 <= u <= MAX_DECIMAL4
          write_primitive_header(io, PrimitiveType::Decimal4)
          io.write_byte(dec.scale)
          write_le(io, u.to_i32)
        elsif dec.scale <= 18_u8 && -MAX_DECIMAL8 <= u <= MAX_DECIMAL8
          write_primitive_header(io, PrimitiveType::Decimal8)
          io.write_byte(dec.scale)
          write_le(io, u.to_i64)
        else
          unless -MAX_DECIMAL16 <= u <= MAX_DECIMAL16
            raise VariantError.new("Decimal #{dec} exceeds the maximum precision of 38 digits")
          end
          write_primitive_header(io, PrimitiveType::Decimal16)
          io.write_byte(dec.scale)
          lo = (u & 0xFFFF_FFFF_FFFF_FFFF_i128).to_u64!
          hi = ((u >> 64) & 0xFFFF_FFFF_FFFF_FFFF_i128).to_u64!
          write_le(io, lo)
          write_le(io, hi)
        end
      end

      private def write_object_payload(io : IO, entries : Array({Int32, Bytes})) : Nil
        num_elements = entries.size
        max_fid = 0_u32
        total_val_bytes = 0_u32
        entries.each do |(fid, val_bytes)|
          max_fid = fid.to_u32 if fid.to_u32 > max_fid
          total_val_bytes += val_bytes.size.to_u32
        end

        fid_width = BinaryUtil.byte_width_for(max_fid)
        off_width = BinaryUtil.byte_width_for(total_val_bytes)
        is_large = num_elements > 0xFF

        vheader = (((off_width - 1) & 0x03) | (((fid_width - 1) & 0x03) << 2) | (is_large ? 0x10 : 0x00)).to_u8
        io.write_byte((vheader << 2) | BasicType::Object.value)

        if is_large
          write_le(io, num_elements.to_u32)
        else
          io.write_byte(num_elements.to_u8)
        end

        entries.each do |(fid, _)|
          BinaryUtil.write_uint_le(io, fid.to_u32, fid_width)
        end

        cur_off = 0_u32
        BinaryUtil.write_uint_le(io, cur_off, off_width)
        entries.each do |(_, val_bytes)|
          cur_off += val_bytes.size.to_u32
          BinaryUtil.write_uint_le(io, cur_off, off_width)
        end

        entries.each do |(_, val_bytes)|
          io.write(val_bytes)
        end
      end

      private def write_array_payload(io : IO, elements : Array(Bytes)) : Nil
        num_elements = elements.size
        total_val_bytes = 0_u32
        elements.each { |el| total_val_bytes += el.size.to_u32 }

        off_width = BinaryUtil.byte_width_for(total_val_bytes)
        is_large = num_elements > 0xFF

        vheader = (((off_width - 1) & 0x03) | (is_large ? 0x04 : 0x00)).to_u8
        io.write_byte((vheader << 2) | BasicType::Array.value)

        if is_large
          write_le(io, num_elements.to_u32)
        else
          io.write_byte(num_elements.to_u8)
        end

        cur_off = 0_u32
        BinaryUtil.write_uint_le(io, cur_off, off_width)
        elements.each do |el|
          cur_off += el.size.to_u32
          BinaryUtil.write_uint_le(io, cur_off, off_width)
        end

        elements.each { |el| io.write(el) }
      end

      @[AlwaysInline]
      private def write_le(io : IO, v : Int16 | Int32 | Int64 | UInt32 | UInt64 | Float32 | Float64) : Nil
        IO::ByteFormat::LittleEndian.encode(v, io)
      end
    end

    # Direct single-pass byte-level JSON -> Binary Variant v1 encoder.
    #
    # Eliminates `JSON::Any` DOM allocation, per-key `String` allocations,
    # `Set`/`Hash` dictionary construction, and per-child `IO::Memory` buffers.
    # Uses stack-resident fixed arenas for typical documents (<= 64 nodes/fields),
    # spilling seamlessly to heap arrays for wide objects or large arrays, and
    # emits exact-sized `{metadata, value}` buffers in a single pass.
    #
    # ```
    # meta, val = Arrow::Variant::FastJsonEncoder.encode(%({"id":7,"ok":true}).to_slice)
    # ref = Arrow::Variant::VariantRef.new(meta, val)
    # puts ref.get("id").try(&.as_i64) # => 7
    # ```
    struct FastJsonEncoder
      private MAX_DEPTH     = 128
      private INLINE_CAP    =  64
      private LOCAL_OBJ_CAP =   8
      private LOCAL_ARR_CAP =  16

      private POW10 = StaticArray[
        1.0,
        1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10,
        1e11, 1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20,
        1e21, 1e22,
      ]

      private enum JKind : UInt8
        Null   = 0
        True   = 1
        False  = 2
        Int    = 3
        Float  = 4
        Str    = 5
        Array  = 6
        Object = 7
        BigInt = 8
      end

      private struct JNode
        property kind : JKind
        property a : Int32
        property b : Int32
        property val : Int64
        property enc_size : Int32
        # Size of the members of a container, or 1 for a string in `@unescaped`.
        property aux : Int32

        def initialize(
          @kind : JKind = JKind::Null,
          @a : Int32 = 0,
          @b : Int32 = 0,
          @val : Int64 = 0_i64,
          @enc_size : Int32 = 0,
          @aux : Int32 = 0,
        )
        end
      end

      private struct JField
        property key_off : Int32
        property key_len : Int32
        property key_unesc : Bool
        property val_node : Int32
        property field_id : Int32

        def initialize(
          @key_off : Int32 = 0,
          @key_len : Int32 = 0,
          @key_unesc : Bool = false,
          @val_node : Int32 = 0,
          @field_id : Int32 = 0,
        )
        end
      end

      # Encodes raw UTF-8 JSON bytes into Binary Variant v1 `{metadata, value}` buffers.
      #
      # Raises `JSON::ParseException` on malformed JSON input or `VariantError`
      # if the document is nested too deeply or its Variant would exceed 2 GiB.
      def self.encode(json_bytes : Bytes) : {Bytes, Bytes}
        nodes_buf = uninitialized StaticArray(JNode, 64)
        fields_buf = uninitialized StaticArray(JField, 64)
        elems_buf = uninitialized StaticArray(Int32, 64)
        enc = new(json_bytes, nodes_buf.to_unsafe, fields_buf.to_unsafe, elems_buf.to_unsafe)
        enc.run
      rescue OverflowError
        raise VariantError.new("The Variant of this JSON document exceeds 2 GiB")
      end

      @ptr : Pointer(UInt8)
      @len : Int32
      @pos : Int32 = 0
      @depth : Int32 = 0

      @nodes_inline_ptr : Pointer(JNode)
      @nodes_heap : Array(JNode)? = nil
      @nodes_len : Int32 = 0

      @fields_inline_ptr : Pointer(JField)
      @fields_heap : Array(JField)? = nil
      @fields_len : Int32 = 0

      @elems_inline_ptr : Pointer(Int32)
      @elems_heap : Array(Int32)? = nil
      @elems_len : Int32 = 0

      @unescaped : Array(UInt8)? = nil

      # :nodoc:
      def initialize(
        json_bytes : Bytes,
        @nodes_inline_ptr : Pointer(JNode),
        @fields_inline_ptr : Pointer(JField),
        @elems_inline_ptr : Pointer(Int32),
      )
        @ptr = json_bytes.to_unsafe
        @len = json_bytes.size
      end

      # :nodoc:
      def run : {Bytes, Bytes}
        skip_ws
        if @pos >= @len
          raise JSON::ParseException.new("Unexpected end of JSON input", 1, @pos + 1)
        end
        root = parse_value
        skip_ws
        if @pos < @len
          raise JSON::ParseException.new("Unexpected trailing JSON token", 1, @pos + 1)
        end

        unesc_ptr = (u = @unescaped) ? u.to_unsafe : Pointer(UInt8).null
        nptr = nodes_ptr
        fptr = fields_ptr
        eptr = elems_ptr

        meta_bytes = build_metadata_and_assign_fids(fptr, unesc_ptr)
        compute_sizes_and_sort_objects(nptr, fptr, eptr)

        root_size = nptr[root].enc_size
        val_bytes = Bytes.new(root_size)
        write_node(root, val_bytes.to_unsafe, nptr, fptr, eptr, unesc_ptr)
        {meta_bytes, val_bytes}
      end

      @[AlwaysInline]
      private def nodes_ptr : Pointer(JNode)
        if h = @nodes_heap
          h.to_unsafe
        else
          @nodes_inline_ptr
        end
      end

      @[AlwaysInline]
      private def fields_ptr : Pointer(JField)
        if h = @fields_heap
          h.to_unsafe
        else
          @fields_inline_ptr
        end
      end

      @[AlwaysInline]
      private def elems_ptr : Pointer(Int32)
        if h = @elems_heap
          h.to_unsafe
        else
          @elems_inline_ptr
        end
      end

      @[AlwaysInline]
      private def push_node(node : JNode) : Int32
        idx = @nodes_len
        if h = @nodes_heap
          h << node
        elsif idx < INLINE_CAP
          @nodes_inline_ptr[idx] = node
        else
          h = Array(JNode).new(INLINE_CAP * 2)
          INLINE_CAP.times { |i| h << @nodes_inline_ptr[i] }
          h << node
          @nodes_heap = h
        end
        @nodes_len = idx + 1
        idx
      end

      private def append_fields(src : Pointer(JField), count : Int32) : Int32
        start = @fields_len
        return start if count == 0
        needed = start + count
        if h = @fields_heap
          count.times { |i| h << src[i] }
        elsif needed <= INLINE_CAP
          (@fields_inline_ptr + start).copy_from(src, count)
        else
          cap = Math.max(INLINE_CAP * 2, needed)
          h = Array(JField).new(cap)
          start.times { |i| h << @fields_inline_ptr[i] }
          count.times { |i| h << src[i] }
          @fields_heap = h
        end
        @fields_len = needed
        start
      end

      private def append_elems(src : Pointer(Int32), count : Int32) : Int32
        start = @elems_len
        return start if count == 0
        needed = start + count
        if h = @elems_heap
          count.times { |i| h << src[i] }
        elsif needed <= INLINE_CAP
          (@elems_inline_ptr + start).copy_from(src, count)
        else
          cap = Math.max(INLINE_CAP * 2, needed)
          h = Array(Int32).new(cap)
          start.times { |i| h << @elems_inline_ptr[i] }
          count.times { |i| h << src[i] }
          @elems_heap = h
        end
        @elems_len = needed
        start
      end

      @[AlwaysInline]
      private def skip_ws : Nil
        while @pos < @len
          b = @ptr[@pos]
          break unless b == 0x20_u8 || b == 0x09_u8 || b == 0x0A_u8 || b == 0x0D_u8
          @pos += 1
        end
      end

      private def parse_value : Int32
        skip_ws
        if @pos >= @len
          raise JSON::ParseException.new("Unexpected end of JSON value", 1, @pos + 1)
        end

        b = @ptr[@pos]
        case b
        when '{'.ord.to_u8
          parse_object
        when '['.ord.to_u8
          parse_array
        when '"'.ord.to_u8
          off, slen, is_unesc = parse_string_raw
          push_node(JNode.new(JKind::Str, off, slen, aux: is_unesc ? 1 : 0))
        when 't'.ord.to_u8
          if @pos + 4 <= @len && @ptr[@pos + 1] == 'r'.ord.to_u8 && @ptr[@pos + 2] == 'u'.ord.to_u8 && @ptr[@pos + 3] == 'e'.ord.to_u8
            @pos += 4
            push_node(JNode.new(JKind::True))
          else
            raise JSON::ParseException.new("Invalid JSON literal", 1, @pos + 1)
          end
        when 'f'.ord.to_u8
          if @pos + 5 <= @len && @ptr[@pos + 1] == 'a'.ord.to_u8 && @ptr[@pos + 2] == 'l'.ord.to_u8 && @ptr[@pos + 3] == 's'.ord.to_u8 && @ptr[@pos + 4] == 'e'.ord.to_u8
            @pos += 5
            push_node(JNode.new(JKind::False))
          else
            raise JSON::ParseException.new("Invalid JSON literal", 1, @pos + 1)
          end
        when 'n'.ord.to_u8
          if @pos + 4 <= @len && @ptr[@pos + 1] == 'u'.ord.to_u8 && @ptr[@pos + 2] == 'l'.ord.to_u8 && @ptr[@pos + 3] == 'l'.ord.to_u8
            @pos += 4
            push_node(JNode.new(JKind::Null))
          else
            raise JSON::ParseException.new("Invalid JSON literal", 1, @pos + 1)
          end
        when '-'.ord.to_u8, '0'.ord.to_u8..'9'.ord.to_u8
          parse_number
        else
          raise JSON::ParseException.new("Unexpected JSON byte 0x#{b.to_s(16)}", 1, @pos + 1)
        end
      end

      private def parse_object : Int32
        @depth += 1
        if @depth > MAX_DEPTH
          raise VariantError.new("JSON nesting depth exceeds maximum (#{MAX_DEPTH})")
        end
        @pos += 1 # skip '{'
        node_idx = push_node(JNode.new(JKind::Object))

        skip_ws
        if @pos < @len && @ptr[@pos] == '}'.ord.to_u8
          @pos += 1
          @depth -= 1
          return node_idx
        end

        local_buf = uninitialized StaticArray(JField, 8)
        overflow : Array(JField)? = nil
        count = 0

        loop do
          skip_ws
          unless @pos < @len && @ptr[@pos] == '"'.ord.to_u8
            raise JSON::ParseException.new("Expected JSON object key string", 1, @pos + 1)
          end
          k_off, k_len, k_unesc = parse_string_raw
          skip_ws
          unless @pos < @len && @ptr[@pos] == ':'.ord.to_u8
            raise JSON::ParseException.new("Expected ':' after JSON object key", 1, @pos + 1)
          end
          @pos += 1

          val_idx = parse_value
          fld = JField.new(k_off, k_len, k_unesc, val_idx, 0)
          if ov = overflow
            ov << fld
          elsif count < LOCAL_OBJ_CAP
            local_buf.to_unsafe[count] = fld
          else
            ov = Array(JField).new(LOCAL_OBJ_CAP * 2)
            LOCAL_OBJ_CAP.times { |i| ov << local_buf.to_unsafe[i] }
            ov << fld
            overflow = ov
          end
          count += 1

          skip_ws
          if @pos >= @len
            raise JSON::ParseException.new("Unterminated JSON object", 1, @pos + 1)
          end
          sep = @ptr[@pos]
          if sep == ','.ord.to_u8
            @pos += 1
          elsif sep == '}'.ord.to_u8
            @pos += 1
            break
          else
            raise JSON::ParseException.new("Expected ',' or '}' in JSON object", 1, @pos + 1)
          end
        end

        start = if ov = overflow
                  append_fields(ov.to_unsafe, count)
                else
                  append_fields(local_buf.to_unsafe, count)
                end

        np = nodes_ptr + node_idx
        np.value = JNode.new(JKind::Object, start, count)
        @depth -= 1
        node_idx
      end

      private def parse_array : Int32
        @depth += 1
        if @depth > MAX_DEPTH
          raise VariantError.new("JSON nesting depth exceeds maximum (#{MAX_DEPTH})")
        end
        @pos += 1 # skip '['
        node_idx = push_node(JNode.new(JKind::Array))

        skip_ws
        if @pos < @len && @ptr[@pos] == ']'.ord.to_u8
          @pos += 1
          @depth -= 1
          return node_idx
        end

        local_buf = uninitialized StaticArray(Int32, 16)
        overflow : Array(Int32)? = nil
        count = 0

        loop do
          el_idx = parse_value
          if ov = overflow
            ov << el_idx
          elsif count < LOCAL_ARR_CAP
            local_buf.to_unsafe[count] = el_idx
          else
            ov = Array(Int32).new(LOCAL_ARR_CAP * 2)
            LOCAL_ARR_CAP.times { |i| ov << local_buf.to_unsafe[i] }
            ov << el_idx
            overflow = ov
          end
          count += 1

          skip_ws
          if @pos >= @len
            raise JSON::ParseException.new("Unterminated JSON array", 1, @pos + 1)
          end
          sep = @ptr[@pos]
          if sep == ','.ord.to_u8
            @pos += 1
          elsif sep == ']'.ord.to_u8
            @pos += 1
            break
          else
            raise JSON::ParseException.new("Expected ',' or ']' in JSON array", 1, @pos + 1)
          end
        end

        start = if ov = overflow
                  append_elems(ov.to_unsafe, count)
                else
                  append_elems(local_buf.to_unsafe, count)
                end

        np = nodes_ptr + node_idx
        np.value = JNode.new(JKind::Array, start, count)
        @depth -= 1
        node_idx
      end

      @[AlwaysInline]
      private def parse_string_raw : {Int32, Int32, Bool}
        @pos += 1 # skip opening '"'
        start = @pos
        while @pos < @len
          b = @ptr[@pos]
          if b == '"'.ord.to_u8
            slen = @pos - start
            @pos += 1
            return {start, slen, false}
          elsif b == '\\'.ord.to_u8
            return parse_string_escaped(start)
          elsif b < 0x20_u8
            raise JSON::ParseException.new("Unescaped control character in JSON string", 1, @pos + 1)
          end
          @pos += 1
        end
        raise JSON::ParseException.new("Unterminated JSON string", 1, @pos + 1)
      end

      private def parse_string_escaped(start : Int32) : {Int32, Int32, Bool}
        buf = @unescaped ||= Array(UInt8).new(64)
        out_start = buf.size
        prefix_len = @pos - start
        if prefix_len > 0
          i = start
          while i < @pos
            buf << @ptr[i]
            i += 1
          end
        end

        while @pos < @len
          b = @ptr[@pos]
          @pos += 1
          if b == '"'.ord.to_u8
            return {out_start, buf.size - out_start, true}
          elsif b == '\\'.ord.to_u8
            if @pos >= @len
              raise JSON::ParseException.new("Unterminated escape in JSON string", 1, @pos + 1)
            end
            esc = @ptr[@pos]
            @pos += 1
            case esc
            when '"'.ord.to_u8  then buf << '"'.ord.to_u8
            when '\\'.ord.to_u8 then buf << '\\'.ord.to_u8
            when '/'.ord.to_u8  then buf << '/'.ord.to_u8
            when 'b'.ord.to_u8  then buf << 0x08_u8
            when 'f'.ord.to_u8  then buf << 0x0C_u8
            when 'n'.ord.to_u8  then buf << 0x0A_u8
            when 'r'.ord.to_u8  then buf << 0x0D_u8
            when 't'.ord.to_u8  then buf << 0x09_u8
            when 'u'.ord.to_u8
              cp = read_hex4
              if cp >= 0xD800_u32 && cp <= 0xDBFF_u32
                if @pos + 6 <= @len && @ptr[@pos] == '\\'.ord.to_u8 && @ptr[@pos + 1] == 'u'.ord.to_u8
                  @pos += 2
                  lo = read_hex4
                  if lo >= 0xDC00_u32 && lo <= 0xDFFF_u32
                    cp = 0x10000_u32 + ((cp - 0xD800_u32) << 10) + (lo - 0xDC00_u32)
                  else
                    raise JSON::ParseException.new("Invalid low surrogate in JSON string", 1, @pos + 1)
                  end
                else
                  raise JSON::ParseException.new("Unpaired high surrogate in JSON string", 1, @pos + 1)
                end
              elsif cp >= 0xDC00_u32 && cp <= 0xDFFF_u32
                raise JSON::ParseException.new("Unpaired low surrogate in JSON string", 1, @pos + 1)
              end
              append_utf8_codepoint(buf, cp)
            else
              raise JSON::ParseException.new("Invalid JSON escape sequence", 1, @pos + 1)
            end
          elsif b < 0x20_u8
            raise JSON::ParseException.new("Unescaped control character in JSON string", 1, @pos + 1)
          else
            buf << b
          end
        end
        raise JSON::ParseException.new("Unterminated JSON string", 1, @pos + 1)
      end

      private def read_hex4 : UInt32
        if @pos + 4 > @len
          raise JSON::ParseException.new("Truncated \\uXXXX escape in JSON string", 1, @pos + 1)
        end
        val = 0_u32
        4.times do
          b = @ptr[@pos]
          @pos += 1
          digit = if b >= '0'.ord.to_u8 && b <= '9'.ord.to_u8
                    (b - '0'.ord.to_u8).to_u32
                  elsif b >= 'a'.ord.to_u8 && b <= 'f'.ord.to_u8
                    (b - 'a'.ord.to_u8 + 10).to_u32
                  elsif b >= 'A'.ord.to_u8 && b <= 'F'.ord.to_u8
                    (b - 'A'.ord.to_u8 + 10).to_u32
                  else
                    raise JSON::ParseException.new("Invalid hex digit in \\uXXXX escape", 1, @pos)
                  end
          val = (val << 4) | digit
        end
        val
      end

      private def append_utf8_codepoint(buf : Array(UInt8), cp : UInt32) : Nil
        if cp <= 0x7F_u32
          buf << cp.to_u8
        elsif cp <= 0x7FF_u32
          buf << (0xC0_u32 | (cp >> 6)).to_u8
          buf << (0x80_u32 | (cp & 0x3F_u32)).to_u8
        elsif cp <= 0xFFFF_u32
          buf << (0xE0_u32 | (cp >> 12)).to_u8
          buf << (0x80_u32 | ((cp >> 6) & 0x3F_u32)).to_u8
          buf << (0x80_u32 | (cp & 0x3F_u32)).to_u8
        else
          buf << (0xF0_u32 | (cp >> 18)).to_u8
          buf << (0x80_u32 | ((cp >> 12) & 0x3F_u32)).to_u8
          buf << (0x80_u32 | ((cp >> 6) & 0x3F_u32)).to_u8
          buf << (0x80_u32 | (cp & 0x3F_u32)).to_u8
        end
      end

      private def parse_number : Int32
        num_start = @pos
        neg = false
        if @ptr[@pos] == '-'.ord.to_u8
          neg = true
          @pos += 1
        end

        if @pos >= @len
          raise JSON::ParseException.new("Invalid JSON number", 1, @pos + 1)
        end

        first = @ptr[@pos]
        unless first >= '0'.ord.to_u8 && first <= '9'.ord.to_u8
          raise JSON::ParseException.new("Invalid JSON number", 1, @pos + 1)
        end

        u = (first - '0'.ord.to_u8).to_u64
        @pos += 1
        overflow = false

        if first == '0'.ord.to_u8
          if @pos < @len
            nb = @ptr[@pos]
            if nb >= '0'.ord.to_u8 && nb <= '9'.ord.to_u8
              raise JSON::ParseException.new("Leading zero in JSON number", 1, @pos + 1)
            end
          end
        else
          while @pos < @len
            b = @ptr[@pos]
            break unless b >= '0'.ord.to_u8 && b <= '9'.ord.to_u8
            d = (b - '0'.ord.to_u8).to_u64
            if !overflow
              if u <= 1_844_674_407_370_955_160_u64
                u = u &* 10_u64 &+ d
              else
                overflow = true
              end
            end
            @pos += 1
          end
        end

        is_float = false
        frac_digits = 0
        if @pos < @len && @ptr[@pos] == '.'.ord.to_u8
          is_float = true
          @pos += 1
          frac_start = @pos
          while @pos < @len
            b = @ptr[@pos]
            break unless b >= '0'.ord.to_u8 && b <= '9'.ord.to_u8
            d = (b - '0'.ord.to_u8).to_u64
            if !overflow
              if u <= 900_719_925_474_098_u64
                u = u &* 10_u64 &+ d
              else
                overflow = true
              end
            end
            frac_digits += 1
            @pos += 1
          end
          if @pos == frac_start
            raise JSON::ParseException.new("Expected fractional digits in JSON number", 1, @pos + 1)
          end
        end

        has_exp = false
        if @pos < @len && (@ptr[@pos] == 'e'.ord.to_u8 || @ptr[@pos] == 'E'.ord.to_u8)
          is_float = true
          has_exp = true
          @pos += 1
          if @pos < @len && (@ptr[@pos] == '+'.ord.to_u8 || @ptr[@pos] == '-'.ord.to_u8)
            @pos += 1
          end
          exp_start = @pos
          while @pos < @len && @ptr[@pos] >= '0'.ord.to_u8 && @ptr[@pos] <= '9'.ord.to_u8
            @pos += 1
          end
          if @pos == exp_start
            raise JSON::ParseException.new("Expected exponent digits in JSON number", 1, @pos + 1)
          end
        end

        if !is_float
          if !overflow
            if neg
              if u <= 9_223_372_036_854_775_807_u64
                return push_node(JNode.new(JKind::Int, val: -(u.to_i64)))
              elsif u == 9_223_372_036_854_775_808_u64
                return push_node(JNode.new(JKind::Int, val: Int64::MIN))
              end
            elsif u <= 9_223_372_036_854_775_807_u64
              return push_node(JNode.new(JKind::Int, val: u.to_i64))
            end
          end
          # Beyond Int64 a Decimal16 still holds up to 38 digits exactly.
          if @pos - num_start - (neg ? 1 : 0) <= 38
            return push_node(JNode.new(JKind::BigInt, num_start, @pos - num_start))
          end
          f = parse_float_strtod(num_start, @pos)
          return push_node(JNode.new(JKind::Float, val: f.unsafe_as(Int64)))
        end

        if !has_exp && !overflow && u <= 9_007_199_254_740_991_u64 && frac_digits <= 22
          f = u.to_f64 / POW10.unsafe_fetch(frac_digits)
          f = -f if neg
          return push_node(JNode.new(JKind::Float, val: f.unsafe_as(Int64)))
        end

        f = parse_float_strtod(num_start, @pos)
        push_node(JNode.new(JKind::Float, val: f.unsafe_as(Int64)))
      end

      private def parse_float_strtod(start : Int32, finish : Int32) : Float64
        n = finish - start
        value = if n < 64
                  buf = uninitialized StaticArray(UInt8, 64)
                  buf.to_unsafe.copy_from(@ptr + start, n)
                  buf.to_unsafe[n] = 0_u8
                  LibC.strtod(buf.to_unsafe.as(LibC::Char*), nil)
                else
                  LibC.strtod(String.new(Bytes.new(@ptr + start, n)), nil)
                end
        raise VariantError.new("JSON number is outside the Float64 range") unless value.finite?
        value
      end

      private def parse_big_int(start : Int32, length : Int32) : Int128
        String.new(Bytes.new(@ptr + start, length)).to_i128
      end

      @[AlwaysInline]
      protected def self.field_key_ptr_len(f : JField, src_ptr : Pointer(UInt8), unesc_ptr : Pointer(UInt8)) : {Pointer(UInt8), Int32}
        if f.key_unesc
          {unesc_ptr + f.key_off, f.key_len}
        else
          {src_ptr + f.key_off, f.key_len}
        end
      end

      @[AlwaysInline]
      protected def self.compare_field_keys(a : JField, b : JField, src_ptr : Pointer(UInt8), unesc_ptr : Pointer(UInt8)) : Int32
        ap, alen = field_key_ptr_len(a, src_ptr, unesc_ptr)
        bp, blen = field_key_ptr_len(b, src_ptr, unesc_ptr)
        min_len = alen < blen ? alen : blen
        if min_len > 0
          a0 = ap[0]
          b0 = bp[0]
          return a0 < b0 ? -1 : 1 if a0 != b0
          if min_len > 1
            cmp = LibC.memcmp((ap + 1).as(Void*), (bp + 1).as(Void*), (min_len - 1).to_u64)
            return cmp < 0 ? -1 : 1 if cmp != 0
          end
        end
        alen <=> blen
      end

      private def build_metadata_and_assign_fids(fptr : Pointer(JField), unesc_ptr : Pointer(UInt8)) : Bytes
        n = @fields_len
        return VariantMetadata::EMPTY_BYTES if n == 0
        src_ptr = @ptr

        if n <= INLINE_CAP
          order_inline = uninitialized StaticArray(Int32, 64)
          uniq_inline = uninitialized StaticArray(Int32, 64)
          optr = order_inline.to_unsafe
          uptr = uniq_inline.to_unsafe
          i = 0
          while i < n
            optr[i] = i
            i += 1
          end
          sort_key_order_inline(optr, n, fptr, src_ptr, unesc_ptr)
          build_metadata_from_sorted_order(optr, uptr, n, fptr, src_ptr, unesc_ptr)
        else
          order_heap = Array(Int32).new(n) { |i| i }
          order_heap.sort! { |ia, ib| FastJsonEncoder.compare_field_keys(fptr[ia], fptr[ib], src_ptr, unesc_ptr) }
          uniq_heap = Array(Int32).new(n, 0)
          build_metadata_from_sorted_order(order_heap.to_unsafe, uniq_heap.to_unsafe, n, fptr, src_ptr, unesc_ptr)
        end
      end

      private def sort_key_order_inline(optr : Pointer(Int32), n : Int32, fptr : Pointer(JField), src_ptr : Pointer(UInt8), unesc_ptr : Pointer(UInt8)) : Nil
        # Insertion sort — optimal for small N (<= 64 keys), zero allocations
        i = 1
        while i < n
          key_idx = optr[i]
          key_f = fptr[key_idx]
          j = i - 1
          while j >= 0 && FastJsonEncoder.compare_field_keys(fptr[optr[j]], key_f, src_ptr, unesc_ptr) > 0
            optr[j + 1] = optr[j]
            j -= 1
          end
          optr[j + 1] = key_idx
          i += 1
        end
      end

      private def build_metadata_from_sorted_order(
        optr : Pointer(Int32),
        uptr : Pointer(Int32),
        n : Int32,
        fptr : Pointer(JField),
        src_ptr : Pointer(UInt8),
        unesc_ptr : Pointer(UInt8),
      ) : Bytes
        # Deduplicate sorted keys and assign dense field_ids directly into fptr
        first_idx = optr[0]
        first_f = fptr[first_idx]
        first_f.field_id = 0
        fptr[first_idx] = first_f
        uptr[0] = first_idx
        dict_size = 1
        total_str_bytes = first_f.key_len.to_u64
        prev_f = first_f

        i = 1
        while i < n
          cur_idx = optr[i]
          cur_f = fptr[cur_idx]
          if FastJsonEncoder.compare_field_keys(prev_f, cur_f, src_ptr, unesc_ptr) == 0
            cur_f.field_id = dict_size - 1
            fptr[cur_idx] = cur_f
          else
            cur_f.field_id = dict_size
            fptr[cur_idx] = cur_f
            uptr[dict_size] = cur_idx
            dict_size += 1
            total_str_bytes += cur_f.key_len.to_u64
            prev_f = cur_f
          end
          i += 1
        end

        max_num = Math.max(dict_size.to_u64, total_str_bytes)
        if max_num > UInt32::MAX.to_u64
          raise VariantError.new("VariantMetadata exceeds 4 GiB offset limit")
        end

        off_size = BinaryUtil.byte_width_for(max_num.to_u32)
        header = VERSION | 0x10_u8 | (((off_size - 1).to_u8 & 0x03_u8) << 6)
        meta_size = 1 + off_size + (dict_size + 1) * off_size + total_str_bytes.to_i32
        meta = Bytes.new(meta_size)
        p = meta.to_unsafe
        p[0] = header
        p += 1
        p = BinaryUtil.write_uint_le_ptr(p, dict_size.to_u32, off_size)

        cur_off = 0_u32
        p = BinaryUtil.write_uint_le_ptr(p, cur_off, off_size)
        k = 0
        while k < dict_size
          cur_off += fptr[uptr[k]].key_len.to_u32
          p = BinaryUtil.write_uint_le_ptr(p, cur_off, off_size)
          k += 1
        end

        k = 0
        while k < dict_size
          kp, klen = FastJsonEncoder.field_key_ptr_len(fptr[uptr[k]], src_ptr, unesc_ptr)
          if klen > 0
            p.copy_from(kp, klen)
            p += klen
          end
          k += 1
        end

        meta
      end

      private def compute_sizes_and_sort_objects(nptr : Pointer(JNode), fptr : Pointer(JField), eptr : Pointer(Int32)) : Nil
        # Nodes are allocated pre-order (child index > parent index), so reverse
        # iteration is guaranteed bottom-up post-order with zero recursion!
        ni = @nodes_len - 1
        while ni >= 0
          node = nptr[ni]
          case node.kind
          when JKind::Null, JKind::True, JKind::False
            node.enc_size = 1
          when JKind::Int
            v = node.val
            node.enc_size = if v >= Int8::MIN && v <= Int8::MAX
                              2
                            elsif v >= Int16::MIN && v <= Int16::MAX
                              3
                            elsif v >= Int32::MIN && v <= Int32::MAX
                              5
                            else
                              9
                            end
          when JKind::Float
            node.enc_size = 9
          when JKind::BigInt
            node.enc_size = 18
          when JKind::Str
            slen = node.b
            node.enc_size = slen <= VariantEncoder::SHORT_STRING_MAX_BYTES ? (1 + slen) : (5 + slen)
          when JKind::Array
            start = node.a
            count = node.b
            total_bytes = 0_u32
            k = 0
            while k < count
              total_bytes += nptr[eptr[start + k]].enc_size.to_u32
              k += 1
            end
            off_w = BinaryUtil.byte_width_for(total_bytes)
            hdr_cnt = count > 0xFF ? 4 : 1
            node.aux = total_bytes.to_i32
            node.enc_size = 1 + hdr_cnt + (count + 1) * off_w + total_bytes.to_i32
          when JKind::Object
            start = node.a
            count = node.b
            if count > 1
              sort_object_fields_stably(fptr + start, count)
              # Compact duplicate keys in same object (last occurrence wins)
              w = 0
              k = 0
              while k < count
                cur = fptr[start + k]
                if w > 0 && fptr[start + w - 1].field_id == cur.field_id
                  fptr[start + w - 1] = cur
                else
                  fptr[start + w] = cur
                  w += 1
                end
                k += 1
              end
              count = w
              node.b = count
            end
            max_fid = count > 0 ? fptr[start + count - 1].field_id.to_u32 : 0_u32
            total_bytes = 0_u32
            k = 0
            while k < count
              total_bytes += nptr[fptr[start + k].val_node].enc_size.to_u32
              k += 1
            end
            fid_w = BinaryUtil.byte_width_for(max_fid)
            off_w = BinaryUtil.byte_width_for(total_bytes)
            hdr_cnt = count > 0xFF ? 4 : 1
            node.val = max_fid.to_i64
            node.aux = total_bytes.to_i32
            node.enc_size = 1 + hdr_cnt + count * fid_w + (count + 1) * off_w + total_bytes.to_i32
          end
          nptr[ni] = node
          ni -= 1
        end
      end

      private def sort_object_fields_stably(base : Pointer(JField), count : Int32) : Nil
        if count <= 32
          i = 1
          while i < count
            cur = base[i]
            cur_fid = cur.field_id
            j = i - 1
            while j >= 0 && base[j].field_id > cur_fid
              base[j + 1] = base[j]
              j -= 1
            end
            base[j + 1] = cur
            i += 1
          end
        else
          # Stable O(N log N) sort via index tie-breaking for wide objects (> 32 fields)
          idxs = Array(Int32).new(count) { |i| i }
          idxs.sort! do |a, b|
            cmp = base[a].field_id <=> base[b].field_id
            cmp == 0 ? (a <=> b) : cmp
          end
          tmp = Array(JField).new(count) { |i| base[idxs.unsafe_fetch(i)] }
          base.copy_from(tmp.to_unsafe, count)
        end
      end

      private def write_node(
        node_idx : Int32,
        p : Pointer(UInt8),
        nptr : Pointer(JNode),
        fptr : Pointer(JField),
        eptr : Pointer(Int32),
        unesc_ptr : Pointer(UInt8),
      ) : Pointer(UInt8)
        node = nptr[node_idx]
        case node.kind
        when JKind::Null
          p[0] = (PrimitiveType::Null.value << 2) | BasicType::Primitive.value
          p + 1
        when JKind::True
          p[0] = (PrimitiveType::BooleanTrue.value << 2) | BasicType::Primitive.value
          p + 1
        when JKind::False
          p[0] = (PrimitiveType::BooleanFalse.value << 2) | BasicType::Primitive.value
          p + 1
        when JKind::Int
          v = node.val
          if v >= Int8::MIN && v <= Int8::MAX
            p[0] = (PrimitiveType::Int8.value << 2) | BasicType::Primitive.value
            p[1] = v.to_i8.to_u8!
            p + 2
          elsif v >= Int16::MIN && v <= Int16::MAX
            p[0] = (PrimitiveType::Int16.value << 2) | BasicType::Primitive.value
            IO::ByteFormat::LittleEndian.encode(v.to_i16, Bytes.new(p + 1, 2))
            p + 3
          elsif v >= Int32::MIN && v <= Int32::MAX
            p[0] = (PrimitiveType::Int32.value << 2) | BasicType::Primitive.value
            IO::ByteFormat::LittleEndian.encode(v.to_i32, Bytes.new(p + 1, 4))
            p + 5
          else
            p[0] = (PrimitiveType::Int64.value << 2) | BasicType::Primitive.value
            IO::ByteFormat::LittleEndian.encode(v, Bytes.new(p + 1, 8))
            p + 9
          end
        when JKind::Float
          p[0] = (PrimitiveType::Double.value << 2) | BasicType::Primitive.value
          IO::ByteFormat::LittleEndian.encode(node.val, Bytes.new(p + 1, 8))
          p + 9
        when JKind::BigInt
          p[0] = (PrimitiveType::Decimal16.value << 2) | BasicType::Primitive.value
          p[1] = 0_u8
          IO::ByteFormat::LittleEndian.encode(parse_big_int(node.a, node.b), Bytes.new(p + 2, 16))
          p + 18
        when JKind::Str
          slen = node.b
          src = node.aux == 1 ? (unesc_ptr + node.a) : (@ptr + node.a)
          if slen <= VariantEncoder::SHORT_STRING_MAX_BYTES
            p[0] = ((slen.to_u8) << 2) | BasicType::ShortString.value
            p += 1
            if slen > 0
              p.copy_from(src, slen)
              p += slen
            end
            p
          else
            p[0] = (PrimitiveType::String.value << 2) | BasicType::Primitive.value
            IO::ByteFormat::LittleEndian.encode(slen.to_u32, Bytes.new(p + 1, 4))
            p += 5
            if slen > 0
              p.copy_from(src, slen)
              p += slen
            end
            p
          end
        when JKind::Array
          start = node.a
          count = node.b
          total_bytes = node.aux.to_u32
          off_w = BinaryUtil.byte_width_for(total_bytes)
          is_large = count > 0xFF
          vheader = (((off_w - 1) & 0x03) | (is_large ? 0x04 : 0x00)).to_u8
          p[0] = (vheader << 2) | BasicType::Array.value
          p += 1
          if is_large
            IO::ByteFormat::LittleEndian.encode(count.to_u32, Bytes.new(p, 4))
            p += 4
          else
            p[0] = count.to_u8
            p += 1
          end
          cur_off = 0_u32
          p = BinaryUtil.write_uint_le_ptr(p, cur_off, off_w)
          k = 0
          while k < count
            cur_off += nptr[eptr[start + k]].enc_size.to_u32
            p = BinaryUtil.write_uint_le_ptr(p, cur_off, off_w)
            k += 1
          end
          k = 0
          while k < count
            p = write_node(eptr[start + k], p, nptr, fptr, eptr, unesc_ptr)
            k += 1
          end
          p
        when JKind::Object
          start = node.a
          count = node.b
          max_fid = node.val.to_u32
          total_bytes = node.aux.to_u32
          fid_w = BinaryUtil.byte_width_for(max_fid)
          off_w = BinaryUtil.byte_width_for(total_bytes)
          is_large = count > 0xFF
          vheader = (((off_w - 1) & 0x03) | (((fid_w - 1) & 0x03) << 2) | (is_large ? 0x10 : 0x00)).to_u8
          p[0] = (vheader << 2) | BasicType::Object.value
          p += 1
          if is_large
            IO::ByteFormat::LittleEndian.encode(count.to_u32, Bytes.new(p, 4))
            p += 4
          else
            p[0] = count.to_u8
            p += 1
          end
          k = 0
          while k < count
            p = BinaryUtil.write_uint_le_ptr(p, fptr[start + k].field_id.to_u32, fid_w)
            k += 1
          end
          cur_off = 0_u32
          p = BinaryUtil.write_uint_le_ptr(p, cur_off, off_w)
          k = 0
          while k < count
            cur_off += nptr[fptr[start + k].val_node].enc_size.to_u32
            p = BinaryUtil.write_uint_le_ptr(p, cur_off, off_w)
            k += 1
          end
          k = 0
          while k < count
            p = write_node(fptr[start + k].val_node, p, nptr, fptr, eptr, unesc_ptr)
            k += 1
          end
          p
        else
          p
        end
      end
    end
  end
end
