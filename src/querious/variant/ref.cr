require "base64"
require "json"
require "./metadata"
require "./encoder"

module Querious
  module Variant
    # Zero-copy stack-allocated cursor over a Parquet / Iceberg v3 Binary Variant
    # `{metadata : Bytes, value : Bytes}` pair.
    #
    # - Object field lookup (`#get`) performs O(log N) binary search in sorted
    #   metadata + O(log K) binary search in the object's sorted field-ID table
    #   with **zero parsing of sibling fields** and zero heap allocation!
    # - Array indexing (`#get_index`) is **O(1)** via direct offset table jump!
    # - Path navigation (`#get_path("$.a.b[0].c")`) chains zero-copy lookups!
    struct VariantRef
      getter metadata : VariantMetadata
      getter value : Bytes
      getter offset : Int32
      getter end_offset : Int32

      def self.from_blob(blob : Bytes) : VariantRef
        meta_bytes, val_bytes = VariantBlob.unpack(blob)
        new(VariantMetadata.new(meta_bytes), val_bytes, 0, val_bytes.size)
      end

      def initialize(metadata_bytes : Bytes, value : Bytes)
        initialize(VariantMetadata.new(metadata_bytes), value, 0, value.size)
      end

      def initialize(
        @metadata : VariantMetadata,
        @value : Bytes,
        @offset : Int32 = 0,
        @end_offset : Int32 = @value.size,
      )
        if @offset < 0 || @end_offset > @value.size || @offset >= @end_offset
          raise VariantError.new("Invalid VariantRef slice [#{@offset}, #{@end_offset}) for buffer size #{@value.size}")
        end
      end

      @[AlwaysInline]
      def header_byte : UInt8
        @value[@offset]
      end

      @[AlwaysInline]
      def basic_type : BasicType
        BasicType.from_value(header_byte & 0x03_u8)
      end

      @[AlwaysInline]
      def value_header : UInt8
        header_byte >> 2
      end

      def type : VariantType
        case basic_type
        when BasicType::ShortString
          VariantType::String
        when BasicType::Object
          VariantType::Object
        when BasicType::Array
          VariantType::Array
        when BasicType::Primitive
          case value_header
          when PrimitiveType::Null.value                                           then VariantType::Null
          when PrimitiveType::BooleanTrue.value, PrimitiveType::BooleanFalse.value then VariantType::Boolean
          when PrimitiveType::Int8.value                                           then VariantType::Int8
          when PrimitiveType::Int16.value                                          then VariantType::Int16
          when PrimitiveType::Int32.value                                          then VariantType::Int32
          when PrimitiveType::Int64.value                                          then VariantType::Int64
          when PrimitiveType::Float.value                                          then VariantType::Float32
          when PrimitiveType::Double.value                                         then VariantType::Float64
          when PrimitiveType::Decimal4.value, PrimitiveType::Decimal8.value, PrimitiveType::Decimal16.value
            VariantType::Decimal
          when PrimitiveType::Date.value         then VariantType::Date
          when PrimitiveType::Timestamp.value    then VariantType::Timestamp
          when PrimitiveType::TimestampNTZ.value then VariantType::TimestampNTZ
          when PrimitiveType::Binary.value       then VariantType::Binary
          when PrimitiveType::String.value       then VariantType::String
          else
            raise VariantError.new("Unsupported Variant primitive type ID: #{value_header}")
          end
        else
          raise VariantError.new("Invalid Variant basic type")
        end
      end

      def type_name : String
        type.type_name
      end

      @[AlwaysInline]
      def null? : Bool
        basic_type.primitive? && value_header == PrimitiveType::Null.value
      end

      def as_bool : Bool?
        return nil unless basic_type.primitive?
        case value_header
        when PrimitiveType::BooleanTrue.value  then true
        when PrimitiveType::BooleanFalse.value then false
        else                                        nil
        end
      end

      def as_i64 : Int64?
        return nil unless basic_type.primitive?
        case value_header
        when PrimitiveType::Int8.value
          check_bounds(1)
          @value[@offset + 1].to_i8!.to_i64
        when PrimitiveType::Int16.value
          check_bounds(2)
          IO::ByteFormat::LittleEndian.decode(Int16, @value[@offset + 1, 2]).to_i64
        when PrimitiveType::Int32.value
          check_bounds(4)
          IO::ByteFormat::LittleEndian.decode(Int32, @value[@offset + 1, 4]).to_i64
        when PrimitiveType::Int64.value
          check_bounds(8)
          IO::ByteFormat::LittleEndian.decode(Int64, @value[@offset + 1, 8])
        else
          nil
        end
      end

      def as_f64 : Float64?
        return nil unless basic_type.primitive?
        case value_header
        when PrimitiveType::Float.value
          check_bounds(4)
          IO::ByteFormat::LittleEndian.decode(Float32, @value[@offset + 1, 4]).to_f64
        when PrimitiveType::Double.value
          check_bounds(8)
          IO::ByteFormat::LittleEndian.decode(Float64, @value[@offset + 1, 8])
        when PrimitiveType::Int8.value, PrimitiveType::Int16.value, PrimitiveType::Int32.value, PrimitiveType::Int64.value
          as_i64.try(&.to_f64)
        when PrimitiveType::Decimal4.value, PrimitiveType::Decimal8.value, PrimitiveType::Decimal16.value
          as_decimal.try(&.to_f64)
        else
          nil
        end
      end

      # Zero-copy UTF-8 byte slice when this Variant is a ShortString or Long String.
      def as_str_bytes : Bytes?
        case basic_type
        when BasicType::ShortString
          len = value_header.to_i32
          check_bounds(len)
          @value[@offset + 1, len]
        when BasicType::Primitive
          return nil unless value_header == PrimitiveType::String.value
          check_bounds(4)
          len = IO::ByteFormat::LittleEndian.decode(UInt32, @value[@offset + 1, 4]).to_i32
          check_bounds(4 + len)
          @value[@offset + 5, len]
        else
          nil
        end
      end

      def as_str : String?
        if b = as_str_bytes
          String.new(b)
        end
      end

      def as_bytes : Bytes?
        return nil unless basic_type.primitive? && value_header == PrimitiveType::Binary.value
        check_bounds(4)
        len = IO::ByteFormat::LittleEndian.decode(UInt32, @value[@offset + 1, 4]).to_i32
        check_bounds(4 + len)
        @value[@offset + 5, len]
      end

      def as_date_days : Int32?
        return nil unless basic_type.primitive? && value_header == PrimitiveType::Date.value
        check_bounds(4)
        IO::ByteFormat::LittleEndian.decode(Int32, @value[@offset + 1, 4])
      end

      def as_date : VariantDate?
        as_date_days.try { |d| VariantDate.new(d) }
      end

      def as_timestamp_us : Int64?
        return nil unless basic_type.primitive?
        return nil unless value_header == PrimitiveType::Timestamp.value || value_header == PrimitiveType::TimestampNTZ.value
        check_bounds(8)
        IO::ByteFormat::LittleEndian.decode(Int64, @value[@offset + 1, 8])
      end

      def as_time : Time?
        if us = as_timestamp_us
          VariantTimestamp.new(us).to_time
        elsif d = as_date_days
          VariantDate.new(d).to_time
        end
      end

      def as_decimal : VariantDecimal?
        return nil unless basic_type.primitive?
        case value_header
        when PrimitiveType::Decimal4.value
          check_bounds(5)
          scale = @value[@offset + 1]
          unscaled = IO::ByteFormat::LittleEndian.decode(Int32, @value[@offset + 2, 4]).to_i128
          VariantDecimal.new(unscaled, scale)
        when PrimitiveType::Decimal8.value
          check_bounds(9)
          scale = @value[@offset + 1]
          unscaled = IO::ByteFormat::LittleEndian.decode(Int64, @value[@offset + 2, 8]).to_i128
          VariantDecimal.new(unscaled, scale)
        when PrimitiveType::Decimal16.value
          check_bounds(17)
          scale = @value[@offset + 1]
          lo = IO::ByteFormat::LittleEndian.decode(UInt64, @value[@offset + 2, 8]).to_u128
          hi = IO::ByteFormat::LittleEndian.decode(UInt64, @value[@offset + 10, 8]).to_u128
          combined = (hi << 64) | lo
          unscaled = combined.to_i128!
          VariantDecimal.new(unscaled, scale)
        else
          nil
        end
      end

      # Number of fields (for Object) or elements (for Array); 0 for primitives.
      def size : Int32
        case basic_type
        when BasicType::Object
          num_elements, _, _, _, _, _ = object_layout
          num_elements
        when BasicType::Array
          num_elements, _, _, _ = array_layout
          num_elements
        else
          0
        end
      end

      # Zero-copy O(log N) object field lookup by name (zero parsing of sibling fields).
      def get(field_name : String) : VariantRef?
        get(field_name.to_slice)
      end

      def get(target : Bytes) : VariantRef?
        return nil unless basic_type.object?
        num_elements, fid_width, off_width, fids_start, offs_start, vals_start = object_layout
        return nil if num_elements == 0

        if @metadata.sorted_strings?
          # Fast path: O(log M) binary search in sorted metadata -> O(log K) integer binary search on field_id!
          target_fid = @metadata.find_field_id(target)
          return nil unless target_fid

          lo = 0
          hi = num_elements - 1
          while lo <= hi
            mid = lo + ((hi - lo) >> 1)
            fid = BinaryUtil.read_uint_le(@value, fids_start + mid * fid_width, fid_width).to_i32
            if fid == target_fid
              return child_at_offset(offs_start, vals_start, off_width, mid)
            elsif fid < target_fid
              lo = mid + 1
            else
              hi = mid - 1
            end
          end
          nil
        else
          # Spec guarantees object fields are sorted lexicographically by field name even if metadata is unsorted.
          lo = 0
          hi = num_elements - 1
          while lo <= hi
            mid = lo + ((hi - lo) >> 1)
            fid = BinaryUtil.read_uint_le(@value, fids_start + mid * fid_width, fid_width).to_i32
            cmp = BinaryUtil.compare_bytes(@metadata.field_name_bytes(fid), target)
            if cmp == 0
              return child_at_offset(offs_start, vals_start, off_width, mid)
            elsif cmp < 0
              lo = mid + 1
            else
              hi = mid - 1
            end
          end
          nil
        end
      end

      # Zero-copy O(1) array element indexing.
      def get_index(idx : Int32) : VariantRef?
        return nil unless basic_type.array?
        num_elements, off_width, offs_start, vals_start = array_layout
        return nil if idx < 0 || idx >= num_elements
        child_at_offset(offs_start, vals_start, off_width, idx)
      end

      # Navigates a JSONPath-like expression such as `"$.a.b[0].c"`, `"a.b[0].c"`,
      # `"$['dotted.key'][2]"`, or `"$"` with zero intermediate object decoding.
      def get_path(path : String) : VariantRef?
        p = path.strip
        return self if p.empty? || p == "$"

        pos = 0
        if p.starts_with?('$')
          pos = 1
          pos += 1 if pos < p.size && p[pos] == '.'
        end

        cur : VariantRef = self
        while pos < p.size
          ch = p[pos]
          if ch == '.'
            pos += 1
            next
          elsif ch == '['
            pos += 1
            return nil if pos >= p.size
            if p[pos] == '\'' || p[pos] == '"'
              quote = p[pos]
              pos += 1
              key_start = pos
              while pos < p.size && p[pos] != quote
                pos += 1
              end
              return nil if pos >= p.size
              key = p[key_start...pos]
              pos += 1 # skip closing quote
              return nil unless pos < p.size && p[pos] == ']'
              pos += 1
              nxt = cur.get(key)
              return nil unless nxt
              cur = nxt
            else
              idx_start = pos
              while pos < p.size && p[pos] != ']'
                pos += 1
              end
              return nil if pos >= p.size
              idx_str = p[idx_start...pos].strip
              idx = idx_str.to_i32?
              return nil unless idx
              pos += 1
              nxt = cur.get_index(idx)
              return nil unless nxt
              cur = nxt
            end
          else
            seg_start = pos
            while pos < p.size && p[pos] != '.' && p[pos] != '['
              pos += 1
            end
            key = p[seg_start...pos]
            nxt = cur.get(key)
            return nil unless nxt
            cur = nxt
          end
        end
        cur
      end

      # Iterates over every `{field_name, VariantRef}` of an Object in sorted field order.
      def each_field(& : String, VariantRef ->) : Nil
        return unless basic_type.object?
        num_elements, fid_width, off_width, fids_start, offs_start, vals_start = object_layout
        num_elements.times do |i|
          fid = BinaryUtil.read_uint_le(@value, fids_start + i * fid_width, fid_width).to_i32
          child = child_at_offset(offs_start, vals_start, off_width, i)
          yield @metadata.field_name(fid), child
        end
      end

      # Iterates over every `VariantRef` element of an Array in index order.
      def each_element(& : VariantRef ->) : Nil
        return unless basic_type.array?
        num_elements, off_width, offs_start, vals_start = array_layout
        num_elements.times do |i|
          yield child_at_offset(offs_start, vals_start, off_width, i)
        end
      end

      # Extracts this sub-value as a self-contained framed `VariantBlob` without
      # re-parsing nested children.
      def to_blob : Bytes
        val_slice = @value[@offset, @end_offset - @offset]
        if basic_type.primitive? || basic_type.short_string?
          VariantBlob.pack(VariantMetadata::EMPTY_BYTES, val_slice)
        else
          VariantBlob.pack(@metadata.bytes, val_slice)
        end
      end

      # Converts this `VariantRef` into an owned recursive `VariantValue`.
      def to_value : VariantValue
        case type
        when VariantType::Null         then VariantValue.new(nil)
        when VariantType::Boolean      then VariantValue.new(as_bool.not_nil!)
        when VariantType::Int8         then VariantValue.new(@value[@offset + 1].to_i8!)
        when VariantType::Int16        then VariantValue.new(IO::ByteFormat::LittleEndian.decode(Int16, @value[@offset + 1, 2]))
        when VariantType::Int32        then VariantValue.new(IO::ByteFormat::LittleEndian.decode(Int32, @value[@offset + 1, 4]))
        when VariantType::Int64        then VariantValue.new(as_i64.not_nil!)
        when VariantType::Float32      then VariantValue.new(IO::ByteFormat::LittleEndian.decode(Float32, @value[@offset + 1, 4]))
        when VariantType::Float64      then VariantValue.new(as_f64.not_nil!)
        when VariantType::Decimal      then VariantValue.new(as_decimal.not_nil!)
        when VariantType::Date         then VariantValue.new(as_date.not_nil!)
        when VariantType::Timestamp    then VariantValue.new(VariantTimestamp.new(as_timestamp_us.not_nil!))
        when VariantType::TimestampNTZ then VariantValue.new(VariantTimestampNTZ.new(as_timestamp_us.not_nil!))
        when VariantType::Binary       then VariantValue.new(as_bytes.not_nil!.dup)
        when VariantType::String       then VariantValue.new(as_str.not_nil!)
        when VariantType::Array
          arr = Array(VariantValue).new(size)
          each_element { |el| arr << el.to_value }
          VariantValue.new(arr)
        when VariantType::Object
          h = Hash(String, VariantValue).new(initial_capacity: size)
          each_field { |k, v| h[k] = v.to_value }
          VariantValue.new(h)
        else
          VariantValue.new(nil)
        end
      end

      # Serializes this `VariantRef` to canonical JSON directly from binary bytes
      # with zero intermediate `String` allocations for field names or string values.
      def to_json : String
        est = Math.max(64, (@end_offset - @offset) * 2)
        String.build(est) { |io| write_json_direct(io) }
      end

      def to_json(io : IO) : Nil
        write_json_direct(io)
      end

      private def write_json_escaped_bytes(io : IO, bytes : Bytes) : Nil
        io << '"'
        len = bytes.size
        p = bytes.to_unsafe
        seg_start = 0
        i = 0
        while i < len
          b = p[i]
          if b < 0x20_u8 || b == '"'.ord.to_u8 || b == '\\'.ord.to_u8
            if i > seg_start
              io.write(bytes[seg_start, i - seg_start])
            end
            case b
            when '"'.ord.to_u8  then io << "\\\""
            when '\\'.ord.to_u8 then io << "\\\\"
            when 0x08_u8        then io << "\\b"
            when 0x0C_u8        then io << "\\f"
            when 0x0A_u8        then io << "\\n"
            when 0x0D_u8        then io << "\\r"
            when 0x09_u8        then io << "\\t"
            else
              io << "\\u00"
              hi = b >> 4
              lo = b & 0x0F_u8
              io << (hi < 10 ? ('0'.ord + hi).chr : ('a'.ord + hi - 10).chr)
              io << (lo < 10 ? ('0'.ord + lo).chr : ('a'.ord + lo - 10).chr)
            end
            seg_start = i + 1
          end
          i += 1
        end
        if seg_start < len
          io.write(bytes[seg_start, len - seg_start])
        end
        io << '"'
      end

      protected def write_json_direct(io : IO) : Nil
        case basic_type
        when BasicType::ShortString
          slen = value_header.to_i32
          check_bounds(slen)
          write_json_escaped_bytes(io, @value[@offset + 1, slen])
        when BasicType::Object
          num_elements, fid_width, off_width, fids_start, offs_start, vals_start = object_layout
          io << '{'
          i = 0
          while i < num_elements
            io << ',' if i > 0
            fid = BinaryUtil.read_uint_le(@value, fids_start + i * fid_width, fid_width).to_i32
            write_json_escaped_bytes(io, @metadata.field_name_bytes(fid))
            io << ':'
            child_at_offset(offs_start, vals_start, off_width, i).write_json_direct(io)
            i += 1
          end
          io << '}'
        when BasicType::Array
          num_elements, off_width, offs_start, vals_start = array_layout
          io << '['
          i = 0
          while i < num_elements
            io << ',' if i > 0
            child_at_offset(offs_start, vals_start, off_width, i).write_json_direct(io)
            i += 1
          end
          io << ']'
        when BasicType::Primitive
          case value_header
          when PrimitiveType::Null.value
            io << "null"
          when PrimitiveType::BooleanTrue.value
            io << "true"
          when PrimitiveType::BooleanFalse.value
            io << "false"
          when PrimitiveType::Int8.value
            check_bounds(1)
            @value[@offset + 1].to_i8!.to_s(io)
          when PrimitiveType::Int16.value
            check_bounds(2)
            IO::ByteFormat::LittleEndian.decode(Int16, @value[@offset + 1, 2]).to_s(io)
          when PrimitiveType::Int32.value
            check_bounds(4)
            IO::ByteFormat::LittleEndian.decode(Int32, @value[@offset + 1, 4]).to_s(io)
          when PrimitiveType::Int64.value
            check_bounds(8)
            IO::ByteFormat::LittleEndian.decode(Int64, @value[@offset + 1, 8]).to_s(io)
          when PrimitiveType::Float.value
            check_bounds(4)
            v = IO::ByteFormat::LittleEndian.decode(Float32, @value[@offset + 1, 4]).to_f64
            if v.finite?
              v.to_s(io)
            else
              io << "null"
            end
          when PrimitiveType::Double.value
            check_bounds(8)
            v = IO::ByteFormat::LittleEndian.decode(Float64, @value[@offset + 1, 8])
            if v.finite?
              v.to_s(io)
            else
              io << "null"
            end
          when PrimitiveType::String.value
            check_bounds(4)
            slen = IO::ByteFormat::LittleEndian.decode(UInt32, @value[@offset + 1, 4]).to_i32
            check_bounds(4 + slen)
            write_json_escaped_bytes(io, @value[@offset + 5, slen])
          when PrimitiveType::Decimal4.value, PrimitiveType::Decimal8.value, PrimitiveType::Decimal16.value
            as_decimal.not_nil!.to_s(io)
          when PrimitiveType::Date.value
            io << '"'
            as_date.not_nil!.to_s(io)
            io << '"'
          when PrimitiveType::Timestamp.value
            io << '"'
            VariantTimestamp.new(as_timestamp_us.not_nil!).to_s(io)
            io << '"'
          when PrimitiveType::TimestampNTZ.value
            io << '"'
            VariantTimestampNTZ.new(as_timestamp_us.not_nil!).to_s(io)
            io << '"'
          when PrimitiveType::Binary.value
            io << '"'
            Base64.strict_encode(as_bytes.not_nil!, io)
            io << '"'
          else
            raise VariantError.new("Unsupported Variant primitive type ID: #{value_header}")
          end
        end
      end

      def write_json(jb : JSON::Builder) : Nil
        case type
        when VariantType::Null
          jb.null
        when VariantType::Boolean
          jb.bool(as_bool.not_nil!)
        when VariantType::Int8, VariantType::Int16, VariantType::Int32, VariantType::Int64
          jb.number(as_i64.not_nil!)
        when VariantType::Float32, VariantType::Float64
          v = as_f64.not_nil!
          if v.finite?
            jb.number(v)
          else
            jb.null
          end
        when VariantType::Decimal
          jb.raw(as_decimal.not_nil!.to_s)
        when VariantType::Date
          jb.string(as_date.not_nil!.to_s)
        when VariantType::Timestamp
          jb.string(VariantTimestamp.new(as_timestamp_us.not_nil!).to_s)
        when VariantType::TimestampNTZ
          jb.string(VariantTimestampNTZ.new(as_timestamp_us.not_nil!).to_s)
        when VariantType::Binary
          jb.string(Base64.strict_encode(as_bytes.not_nil!))
        when VariantType::String
          jb.string(as_str.not_nil!)
        when VariantType::Array
          jb.array do
            each_element { |el| el.write_json(jb) }
          end
        when VariantType::Object
          jb.object do
            each_field do |k, v|
              jb.field(k) { v.write_json(jb) }
            end
          end
        end
      end

      @[AlwaysInline]
      private def check_bounds(payload_bytes : Int32) : Nil
        if @offset + 1 + payload_bytes > @end_offset
          raise VariantError.new("Truncated Variant value at offset #{@offset} (need #{payload_bytes} payload bytes)")
        end
      end

      @[AlwaysInline]
      private def object_layout : {Int32, Int32, Int32, Int32, Int32, Int32}
        vh = value_header
        off_width = ((vh & 0x03_u8) + 1).to_i32
        fid_width = (((vh >> 2) & 0x03_u8) + 1).to_i32
        is_large = (vh & 0x10_u8) != 0_u8

        pos = @offset + 1
        num_elements = if is_large
                         n = BinaryUtil.read_uint_le(@value, pos, 4).to_i32
                         pos += 4
                         n
                       else
                         n = BinaryUtil.read_uint_le(@value, pos, 1).to_i32
                         pos += 1
                         n
                       end

        fids_start = pos
        offs_start = fids_start + num_elements * fid_width
        vals_start = offs_start + (num_elements + 1) * off_width
        if vals_start > @end_offset
          raise VariantError.new("Truncated Variant object header at offset #{@offset}")
        end
        {num_elements, fid_width, off_width, fids_start, offs_start, vals_start}
      end

      @[AlwaysInline]
      private def array_layout : {Int32, Int32, Int32, Int32}
        vh = value_header
        off_width = ((vh & 0x03_u8) + 1).to_i32
        is_large = (vh & 0x04_u8) != 0_u8

        pos = @offset + 1
        num_elements = if is_large
                         n = BinaryUtil.read_uint_le(@value, pos, 4).to_i32
                         pos += 4
                         n
                       else
                         n = BinaryUtil.read_uint_le(@value, pos, 1).to_i32
                         pos += 1
                         n
                       end

        offs_start = pos
        vals_start = offs_start + (num_elements + 1) * off_width
        if vals_start > @end_offset
          raise VariantError.new("Truncated Variant array header at offset #{@offset}")
        end
        {num_elements, off_width, offs_start, vals_start}
      end

      @[AlwaysInline]
      private def child_at_offset(offs_start : Int32, vals_start : Int32, off_width : Int32, idx : Int32) : VariantRef
        s_off = BinaryUtil.read_uint_le(@value, offs_start + idx * off_width, off_width).to_i32
        e_off = BinaryUtil.read_uint_le(@value, offs_start + (idx + 1) * off_width, off_width).to_i32
        c_start = vals_start + s_off
        c_end = vals_start + e_off
        if e_off < s_off || c_end > @end_offset
          raise VariantError.new("Corrupt Variant child offsets [#{s_off}, #{e_off})")
        end
        VariantRef.new(@metadata, @value, c_start, c_end)
      end
    end
  end
end
