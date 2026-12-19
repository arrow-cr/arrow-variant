require "json"
require "./metadata"

module Querious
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
    end

    # High-level logical type returned by `VariantRef#type`.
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
        else                                "unknown"
        end
      end
    end

    # Exact fixed-point decimal value for Variant Decimal4/Decimal8/Decimal16.
    struct VariantDecimal
      getter unscaled : Int128
      getter scale : UInt8

      def initialize(@unscaled : Int128, @scale : UInt8)
        raise ArgumentError.new("Decimal scale must be <= 38, got #{@scale}") if @scale > 38_u8
      end

      def to_f64 : Float64
        @unscaled.to_f64 / (10.0 ** @scale.to_i32)
      end

      def to_s(io : IO) : Nil
        if @scale == 0_u8
          io << @unscaled
          return
        end
        neg = @unscaled < 0
        abs_str = @unscaled.abs.to_s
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

    # Calendar date stored as signed Int32 days since 1970-01-01.
    struct VariantDate
      getter days_since_epoch : Int32

      def initialize(@days_since_epoch : Int32)
      end

      def self.from_time(t : Time) : VariantDate
        new((t.to_unix // 86_400_i64).to_i32)
      end

      def to_time : Time
        Time.unix(@days_since_epoch.to_i64 * 86_400_i64)
      end

      def to_s(io : IO) : Nil
        to_time.to_s(io, "%Y-%m-%d")
      end
    end

    # UTC timestamp stored as signed Int64 microseconds since Unix epoch.
    struct VariantTimestamp
      getter micros : Int64

      def initialize(@micros : Int64)
      end

      def self.from_time(t : Time) : VariantTimestamp
        new(t.to_unix * 1_000_000_i64 + (t.nanosecond // 1_000))
      end

      def to_time : Time
        secs = @micros.tdiv(1_000_000_i64)
        rem_us = @micros - secs * 1_000_000_i64
        if rem_us < 0
          secs -= 1_i64
          rem_us += 1_000_000_i64
        end
        Time.unix(secs) + rem_us.microseconds
      end

      def to_s(io : IO) : Nil
        to_time.to_rfc3339(io, fraction_digits: 6)
      end
    end

    # Timezone-naive timestamp stored as signed Int64 microseconds since 1970-01-01 00:00:00.
    struct VariantTimestampNTZ
      getter micros : Int64

      def initialize(@micros : Int64)
      end

      def self.from_time(t : Time) : VariantTimestampNTZ
        new(t.to_unix * 1_000_000_i64 + (t.nanosecond // 1_000))
      end

      def to_time : Time
        VariantTimestamp.new(@micros).to_time
      end

      def to_s(io : IO) : Nil
        to_time.to_s(io, "%Y-%m-%dT%H:%M:%S.%6N")
      end
    end

    # Recursive Crystal value representation for building rich typed Variant payloads.
    struct VariantValue
      alias Raw = Nil | Bool | Int8 | Int16 | Int32 | Int64 | Float32 | Float64 |
                  String | Bytes | Time | VariantDate | VariantTimestamp |
                  VariantTimestampNTZ | VariantDecimal |
                  Array(VariantValue) | Hash(String, VariantValue)

      getter raw : Raw

      def initialize(@raw : Raw)
      end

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

      def self.from_json(json_str : String) : VariantValue
        from_json_any(JSON.parse(json_str))
      end
    end

    # Self-contained framed binary container `[u32_le metadata_len][metadata][value]`
    # for storing a Variant in a single Arrow `BinaryViewArray` column or passing
    # through SQL UDFs with O(1) zero-copy split into `{metadata, value}`.
    module VariantBlob
      extend self

      def pack(metadata : Bytes, value : Bytes) : Bytes
        buf = Bytes.new(4 + metadata.size + value.size)
        IO::ByteFormat::LittleEndian.encode(metadata.size.to_u32, buf[0, 4])
        metadata.copy_to(buf + 4) unless metadata.empty?
        value.copy_to(buf + 4 + metadata.size) unless value.empty?
        buf
      end

      def unpack(blob : Bytes) : {Bytes, Bytes}
        if blob.size < 4
          raise VariantError.new("Truncated VariantBlob: expected >= 4 bytes, got #{blob.size}")
        end
        meta_len = IO::ByteFormat::LittleEndian.decode(UInt32, blob[0, 4]).to_i32
        if meta_len < 3 || 4 + meta_len > blob.size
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
    module VariantEncoder
      extend self

      SHORT_STRING_MAX_BYTES = 63

      # Encodes a JSON string into `{metadata, value}` binary buffers.
      def encode_json(json_str : String) : {Bytes, Bytes}
        encode_json_any(JSON.parse(json_str))
      end

      # Encodes a JSON string into a self-contained framed `VariantBlob`.
      def encode_json_blob(json_str : String) : Bytes
        meta, val = encode_json(json_str)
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

      def encode_blob(raw : VariantValue::Raw) : Bytes
        encode_blob(VariantValue.new(raw))
      end

      # Encodes a `VariantValue` using a pre-built shared `VariantMetadata` dictionary
      # (useful for columnar batch encoding where all rows share one metadata buffer).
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
        meta = VariantMetadata.build(sorted_keys, sorted: true)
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
        if dec.scale <= 9_u8 && u >= Int32::MIN && u <= Int32::MAX
          write_primitive_header(io, PrimitiveType::Decimal4)
          io.write_byte(dec.scale)
          write_le(io, u.to_i32)
        elsif dec.scale <= 18_u8 && u >= Int64::MIN && u <= Int64::MAX
          write_primitive_header(io, PrimitiveType::Decimal8)
          io.write_byte(dec.scale)
          write_le(io, u.to_i64)
        else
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
  end
end
