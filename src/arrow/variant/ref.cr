require "base64"
require "json"
require "./metadata"
require "./encoder"

module Arrow
  module Variant
    # Zero-copy stack-allocated cursor over a Parquet / Iceberg v3 Binary Variant
    # `{metadata : Bytes, value : Bytes}` pair.
    #
    # - Object field lookup (`#get`) performs O(log N) binary search in sorted
    #   metadata + O(log K) binary search in the object's sorted field-ID table
    #   with **zero parsing of sibling fields** and zero heap allocation.
    # - Array indexing (`#get_index`) is **O(1)** via direct offset table jump.
    # - Path navigation (`#get_path("$.a.b[0].c")`) chains zero-copy lookups.
    #
    # ```
    # blob = Arrow::Variant::VariantEncoder.encode_json_blob(%({"items":[{"sku":"A1"}]}))
    # ref = Arrow::Variant::VariantRef.from_blob(blob)
    # puts ref.get_path("$.items[0].sku").try(&.as_str) # => "A1"
    # ```
    struct VariantRef
      # Parsed v1 metadata dictionary shared by this value and its nested children.
      getter metadata : VariantMetadata
      # Raw Binary Variant value buffer backing this cursor.
      getter value : Bytes
      # Inclusive starting byte offset of this value within `#value`.
      getter offset : Int32
      # Exclusive ending byte offset bounding this value within `#value`.
      getter end_offset : Int32

      # Unpacks a framed `VariantBlob` and returns a zero-copy `VariantRef`
      # positioned at the root value.
      #
      # ```
      # blob = Arrow::Variant::VariantEncoder.encode_json_blob(%({"count":3}))
      # ref = Arrow::Variant::VariantRef.from_blob(blob)
      # puts ref.get("count").try(&.as_i64) # => 3
      # ```
      def self.from_blob(blob : Bytes) : VariantRef
        meta_bytes, val_bytes = VariantBlob.unpack(blob)
        new(VariantMetadata.new(meta_bytes), val_bytes, 0, val_bytes.size)
      end

      # Creates a `VariantRef` over the full `value` buffer by parsing `metadata_bytes`
      # into a `VariantMetadata`.
      def initialize(metadata_bytes : Bytes, value : Bytes)
        initialize(VariantMetadata.new(metadata_bytes), value, 0, value.size)
      end

      # Creates a zero-copy `VariantRef` over `value[@offset...@end_offset]` using
      # an already-parsed `VariantMetadata`.
      #
      # Raises `VariantError` if the slice bounds are empty or out of range.
      def initialize(
        @metadata : VariantMetadata,
        value : Bytes,
        @offset : Int32 = 0,
        @end_offset : Int32 = value.size,
      )
        @value = value
        if @offset < 0 || @end_offset > @value.size || @offset >= @end_offset
          raise VariantError.new("Invalid VariantRef slice [#{@offset}, #{@end_offset}) for buffer size #{@value.size}")
        end
      end

      # Returns the raw 1-byte value header (`(value_header << 2) | basic_type`) at `#offset`.
      @[AlwaysInline]
      def header_byte : UInt8
        @value[@offset]
      end

      # Returns the 2-bit `BasicType` category (`Primitive`, `ShortString`, `Object`, or `Array`).
      @[AlwaysInline]
      def basic_type : BasicType
        BasicType.from_value(header_byte & 0x03_u8)
      end

      # Returns the 6-bit value header payload (primitive type ID, short-string
      # byte length, or container layout flags).
      @[AlwaysInline]
      def value_header : UInt8
        header_byte >> 2
      end

      # Decodes and returns the logical `VariantType` of this value.
      #
      # Raises `VariantError` if the header encodes an unknown primitive type ID.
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
          when PrimitiveType::Date.value              then VariantType::Date
          when PrimitiveType::Timestamp.value         then VariantType::Timestamp
          when PrimitiveType::TimestampNTZ.value      then VariantType::TimestampNTZ
          when PrimitiveType::Binary.value            then VariantType::Binary
          when PrimitiveType::String.value            then VariantType::String
          when PrimitiveType::Time.value              then VariantType::Time
          when PrimitiveType::TimestampNanos.value    then VariantType::TimestampNanos
          when PrimitiveType::TimestampNTZNanos.value then VariantType::TimestampNTZNanos
          when PrimitiveType::UUID.value              then VariantType::UUID
          else
            raise VariantError.new("Unsupported Variant primitive type ID: #{value_header}")
          end
        else
          raise VariantError.new("Invalid Variant basic type")
        end
      end

      # Returns the simplified category name of `#type` (see `VariantType#type_name`).
      def type_name : String
        type.type_name
      end

      # Returns `true` if this value is a Variant `Null` primitive.
      @[AlwaysInline]
      def null? : Bool
        basic_type.primitive? && value_header == PrimitiveType::Null.value
      end

      # Returns the `Bool` value if this is a Variant boolean, or `nil` otherwise.
      def as_bool : Bool?
        return nil unless basic_type.primitive?
        case value_header
        when PrimitiveType::BooleanTrue.value  then true
        when PrimitiveType::BooleanFalse.value then false
        else                                        nil
        end
      end

      # Returns the signed `Int64` value if this is an `Int8`, `Int16`, `Int32`,
      # or `Int64` primitive, or `nil` otherwise.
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

      # Returns the `Float64` value if this is a float, double, integer, or decimal
      # primitive (widening integers and decimals), or `nil` otherwise.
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

      # Returns the `Float32` value if this is a single-precision float, or `nil` otherwise.
      def as_f32 : Float32?
        return nil unless basic_type.primitive? && value_header == PrimitiveType::Float.value
        check_bounds(4)
        IO::ByteFormat::LittleEndian.decode(Float32, @value[@offset + 1, 4])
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
          @value[@offset + 5, long_length]
        else
          nil
        end
      end

      # Returns an allocated `String` if this value is a Variant short or long string,
      # or `nil` otherwise.
      def as_str : String?
        if b = as_str_bytes
          String.new(b)
        end
      end

      # Returns a zero-copy `Bytes` slice if this value is a Variant `Binary` primitive,
      # or `nil` otherwise.
      def as_bytes : Bytes?
        return nil unless basic_type.primitive? && value_header == PrimitiveType::Binary.value
        @value[@offset + 5, long_length]
      end

      # Returns signed days since `1970-01-01` if this value is a Variant `Date`,
      # or `nil` otherwise.
      def as_date_days : Int32?
        return nil unless basic_type.primitive? && value_header == PrimitiveType::Date.value
        check_bounds(4)
        IO::ByteFormat::LittleEndian.decode(Int32, @value[@offset + 1, 4])
      end

      # Returns a `VariantDate` if this value is a Variant `Date`, or `nil` otherwise.
      def as_date : VariantDate?
        as_date_days.try { |d| VariantDate.new(d) }
      end

      # Returns signed microseconds since Unix epoch if this value is a Variant
      # `Timestamp` or `TimestampNTZ`, or `nil` otherwise.
      def as_timestamp_us : Int64?
        return nil unless basic_type.primitive?
        return nil unless value_header == PrimitiveType::Timestamp.value || value_header == PrimitiveType::TimestampNTZ.value
        check_bounds(8)
        IO::ByteFormat::LittleEndian.decode(Int64, @value[@offset + 1, 8])
      end

      # Returns signed nanoseconds since Unix epoch if this value is a Variant
      # `TimestampNanos` or `TimestampNTZNanos`, or `nil` otherwise.
      def as_timestamp_ns : Int64?
        return nil unless basic_type.primitive?
        return nil unless value_header == PrimitiveType::TimestampNanos.value || value_header == PrimitiveType::TimestampNTZNanos.value
        check_bounds(8)
        IO::ByteFormat::LittleEndian.decode(Int64, @value[@offset + 1, 8])
      end

      # Returns the time of day if this value is a Variant `Time`, or `nil` otherwise.
      def as_time_of_day : VariantTime?
        return nil unless basic_type.primitive? && value_header == PrimitiveType::Time.value
        check_bounds(8)
        VariantTime.new(IO::ByteFormat::LittleEndian.decode(Int64, @value[@offset + 1, 8]))
      end

      # Returns the `UUID` if this value is a Variant `UUID`, or `nil` otherwise.
      def as_uuid : ::UUID?
        return nil unless basic_type.primitive? && value_header == PrimitiveType::UUID.value
        check_bounds(16)
        ::UUID.new(@value[@offset + 1, 16])
      end

      # Returns a UTC `Time` if this value is a timestamp of any kind or a `Date`,
      # or `nil` otherwise.
      def as_time : Time?
        if us = as_timestamp_us
          VariantTimestamp.new(us).to_time
        elsif ns = as_timestamp_ns
          VariantTimestampNanos.new(ns).to_time
        elsif d = as_date_days
          VariantDate.new(d).to_time
        end
      end

      # Returns a `VariantDecimal` if this value is a `Decimal4`, `Decimal8`, or
      # `Decimal16` primitive, or `nil` otherwise.
      def as_decimal : VariantDecimal?
        return nil unless basic_type.primitive?
        case value_header
        when PrimitiveType::Decimal4.value
          check_bounds(5)
          scale = @value[@offset + 1]
          unscaled = IO::ByteFormat::LittleEndian.decode(Int32, @value[@offset + 2, 4]).to_i128
          VariantRef.decimal(unscaled, scale)
        when PrimitiveType::Decimal8.value
          check_bounds(9)
          scale = @value[@offset + 1]
          unscaled = IO::ByteFormat::LittleEndian.decode(Int64, @value[@offset + 2, 8]).to_i128
          VariantRef.decimal(unscaled, scale)
        when PrimitiveType::Decimal16.value
          check_bounds(17)
          scale = @value[@offset + 1]
          lo = IO::ByteFormat::LittleEndian.decode(UInt64, @value[@offset + 2, 8]).to_u128
          hi = IO::ByteFormat::LittleEndian.decode(UInt64, @value[@offset + 10, 8]).to_u128
          combined = (hi << 64) | lo
          unscaled = combined.to_i128!
          VariantRef.decimal(unscaled, scale)
        else
          nil
        end
      end

      # :nodoc:
      def self.decimal(unscaled : Int128, scale : UInt8) : VariantDecimal
        raise VariantError.new("Variant decimal scale #{scale} exceeds 38") if scale > 38_u8
        VariantDecimal.new(unscaled, scale)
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

      # Zero-copy O(log N) object field lookup by UTF-8 `Bytes` key
      # with zero heap allocation and zero parsing of sibling fields.
      #
      # Returns `nil` if this value is not an object or does not contain `target`.
      def get(target : Bytes) : VariantRef?
        return nil unless basic_type.object?
        num_elements, fid_width, off_width, fids_start, offs_start, vals_start = object_layout
        return nil if num_elements == 0

        if @metadata.sorted_strings?
          # Fast path: O(log M) binary search in sorted metadata -> O(log K) integer binary search on field_id!
          target_fid = @metadata.find_field_id(target)
          return nil unless target_fid

          if fid_width == 1 && off_width == 1
            vptr = @value.to_unsafe
            lo = 0
            hi = num_elements - 1
            while lo <= hi
              mid = lo + ((hi - lo) >> 1)
              fid = vptr[fids_start + mid].to_i32
              if fid == target_fid
                s_off = vptr[offs_start + mid].to_i32
                total_off = vptr[offs_start + num_elements].to_i32
                c_start = vals_start + s_off
                obj_val_end = vals_start + total_off
                if s_off >= total_off || obj_val_end > @end_offset
                  raise VariantError.new("Corrupt Variant child offset #{s_off} (value region size #{total_off})")
                end
                return VariantRef.new(@metadata, @value, c_start, obj_val_end)
              elsif fid < target_fid
                lo = mid + 1
              else
                hi = mid - 1
              end
            end
            return nil
          end

          lo = 0
          hi = num_elements - 1
          while lo <= hi
            mid = lo + ((hi - lo) >> 1)
            fid = BinaryUtil.read_uint_le(@value, fids_start + mid * fid_width, fid_width).to_i32
            if fid == target_fid
              return object_child_at_offset(offs_start, vals_start, off_width, num_elements, mid)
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
              return object_child_at_offset(offs_start, vals_start, off_width, num_elements, mid)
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
      # `"$['dotted.key'][2]"`, or `"$"` with zero heap allocations and zero
      # intermediate object decoding.
      #
      # ```
      # blob = Arrow::Variant::VariantEncoder.encode_json_blob(%({"a":{"b":[{"c":"hi"}]}}))
      # ref = Arrow::Variant::VariantRef.from_blob(blob)
      # puts ref.get_path("$.a.b[0].c").try(&.as_str) # => "hi"
      # ```
      def get_path(path : String) : VariantRef?
        ptr = path.to_unsafe
        pos = 0
        end_pos = path.bytesize

        while pos < end_pos && (ptr[pos] == ' '.ord.to_u8 || ptr[pos] == '\t'.ord.to_u8 || ptr[pos] == '\n'.ord.to_u8 || ptr[pos] == '\r'.ord.to_u8)
          pos &+= 1
        end
        while end_pos > pos && (ptr[end_pos - 1] == ' '.ord.to_u8 || ptr[end_pos - 1] == '\t'.ord.to_u8 || ptr[end_pos - 1] == '\n'.ord.to_u8 || ptr[end_pos - 1] == '\r'.ord.to_u8)
          end_pos &-= 1
        end

        return self if pos == end_pos
        if ptr[pos] == '$'.ord.to_u8
          pos &+= 1
          return self if pos == end_pos
          pos &+= 1 if ptr[pos] == '.'.ord.to_u8
        end

        cur : VariantRef = self
        while pos < end_pos
          ch = ptr[pos]
          if ch == '.'.ord.to_u8
            pos &+= 1
            next
          elsif ch == '['.ord.to_u8
            pos &+= 1
            return nil if pos >= end_pos
            if ptr[pos] == '\''.ord.to_u8 || ptr[pos] == '"'.ord.to_u8
              quote = ptr[pos]
              pos &+= 1
              key_start = pos
              while pos < end_pos && ptr[pos] != quote
                pos &+= 1
              end
              return nil if pos >= end_pos
              key_bytes = Bytes.new(ptr + key_start, pos - key_start)
              pos &+= 1 # skip closing quote
              return nil unless pos < end_pos && ptr[pos] == ']'.ord.to_u8
              pos &+= 1
              nxt = cur.get(key_bytes)
              return nil unless nxt
              cur = nxt
            else
              while pos < end_pos && (ptr[pos] == ' '.ord.to_u8 || ptr[pos] == '\t'.ord.to_u8)
                pos &+= 1
              end
              return nil if pos >= end_pos
              neg = false
              if ptr[pos] == '-'.ord.to_u8
                neg = true
                pos &+= 1
              end
              idx_start = pos
              val = 0_i64
              while pos < end_pos
                b = ptr[pos]
                break unless b >= '0'.ord.to_u8 && b <= '9'.ord.to_u8
                val = val * 10_i64 + (b - '0'.ord.to_u8).to_i64
                return nil if val > Int32::MAX.to_i64 + 1_i64
                pos &+= 1
              end
              return nil if pos == idx_start
              while pos < end_pos && (ptr[pos] == ' '.ord.to_u8 || ptr[pos] == '\t'.ord.to_u8)
                pos &+= 1
              end
              return nil unless pos < end_pos && ptr[pos] == ']'.ord.to_u8
              pos &+= 1
              return nil if neg
              nxt = cur.get_index(val.to_i32)
              return nil unless nxt
              cur = nxt
            end
          else
            seg_start = pos
            while pos < end_pos && ptr[pos] != '.'.ord.to_u8 && ptr[pos] != '['.ord.to_u8
              pos &+= 1
            end
            nxt = cur.get(Bytes.new(ptr + seg_start, pos - seg_start))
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
          child = object_child_at_offset(offs_start, vals_start, off_width, num_elements, i)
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

      # Iterates over the `{field_id, VariantRef}` pairs of an Object in sorted field order.
      protected def each_field_id(& : Int32, VariantRef ->) : Nil
        num_elements, fid_width, off_width, fids_start, offs_start, vals_start = object_layout
        num_elements.times do |i|
          fid = BinaryUtil.read_uint_le(@value, fids_start + i * fid_width, fid_width).to_i32
          yield fid, object_child_at_offset(offs_start, vals_start, off_width, num_elements, i)
        end
      end

      # Returns exactly the bytes that encode this value, without copying them.
      # They refer to field names in `#metadata`.
      def value_bytes : Bytes
        @value[@offset, encoded_byte_size]
      end

      # Extracts this sub-value as a self-contained framed `VariantBlob` without
      # re-parsing nested children.
      def to_blob : Bytes
        val_slice = value_bytes
        if basic_type.primitive? || basic_type.short_string?
          VariantBlob.pack(VariantMetadata::EMPTY_BYTES, val_slice)
        else
          VariantBlob.pack(@metadata.bytes, val_slice)
        end
      end

      private def encoded_byte_size : Int32
        len = case basic_type
              when BasicType::ShortString
                1 + value_header.to_i32
              when BasicType::Primitive
                case value_header
                when PrimitiveType::Null.value, PrimitiveType::BooleanTrue.value, PrimitiveType::BooleanFalse.value
                  1
                when PrimitiveType::Int8.value
                  2
                when PrimitiveType::Int16.value
                  3
                when PrimitiveType::Int32.value, PrimitiveType::Float.value, PrimitiveType::Date.value
                  5
                when PrimitiveType::Int64.value, PrimitiveType::Double.value, PrimitiveType::Timestamp.value, PrimitiveType::TimestampNTZ.value,
                     PrimitiveType::Time.value, PrimitiveType::TimestampNanos.value, PrimitiveType::TimestampNTZNanos.value
                  9
                when PrimitiveType::UUID.value
                  17
                when PrimitiveType::Decimal4.value
                  6
                when PrimitiveType::Decimal8.value
                  10
                when PrimitiveType::Decimal16.value
                  18
                when PrimitiveType::Binary.value, PrimitiveType::String.value
                  5 + long_length
                else
                  raise VariantError.new("Unsupported Variant primitive type ID: #{value_header}")
                end
              when BasicType::Object
                num_elements, _, off_width, _, offs_start, vals_start = object_layout
                total_off = BinaryUtil.read_uint_le(@value, offs_start + num_elements * off_width, off_width).to_i32
                (vals_start + total_off) - @offset
              when BasicType::Array
                num_elements, off_width, offs_start, vals_start = array_layout
                total_off = BinaryUtil.read_uint_le(@value, offs_start + num_elements * off_width, off_width).to_i32
                (vals_start + total_off) - @offset
              else
                raise VariantError.new("Invalid Variant basic type")
              end
        if len <= 0 || len > @end_offset - @offset
          raise VariantError.new("Truncated Variant value at offset #{@offset} (need #{len} bytes)")
        end
        len
      end

      # Maximum nesting depth accepted by `#to_value`, `#to_json`, and `#write_json`.
      MAX_DEPTH = 1_000

      # Converts this `VariantRef` into an owned recursive `VariantValue`.
      #
      # Raises `VariantError` if the value is malformed or nested deeper than `MAX_DEPTH`.
      def to_value : VariantValue
        budget = @end_offset - @offset
        build_value(0, pointerof(budget))
      end

      # Every node occupies bytes of its own, so visiting more nodes than there
      # are bytes means that corrupt offsets make children overlap.
      private def visit(depth : Int32, budget : Pointer(Int32)) : Nil
        raise VariantError.new("Variant is nested deeper than #{MAX_DEPTH} levels") if depth > MAX_DEPTH
        header = header_byte
        budget.value -= 1
        if header & 0x03_u8 == 1_u8
          budget.value -= (header >> 2).to_i32
        elsif header == 0x3c_u8 || header == 0x40_u8 # Binary or long String
          budget.value -= long_length
        end
        raise VariantError.new("Corrupt Variant with overlapping values") if budget.value < 0
      end

      protected def build_value(depth : Int32, budget : Pointer(Int32)) : VariantValue
        visit(depth, budget)
        case type
        when VariantType::Null              then VariantValue.new(nil)
        when VariantType::Boolean           then VariantValue.new(as_bool.not_nil!)
        when VariantType::Int8              then VariantValue.new(as_i64.not_nil!.to_i8)
        when VariantType::Int16             then VariantValue.new(as_i64.not_nil!.to_i16)
        when VariantType::Int32             then VariantValue.new(as_i64.not_nil!.to_i32)
        when VariantType::Int64             then VariantValue.new(as_i64.not_nil!)
        when VariantType::Float32           then VariantValue.new(as_f32.not_nil!)
        when VariantType::Float64           then VariantValue.new(as_f64.not_nil!)
        when VariantType::Decimal           then VariantValue.new(as_decimal.not_nil!)
        when VariantType::Date              then VariantValue.new(as_date.not_nil!)
        when VariantType::Timestamp         then VariantValue.new(VariantTimestamp.new(as_timestamp_us.not_nil!))
        when VariantType::TimestampNTZ      then VariantValue.new(VariantTimestampNTZ.new(as_timestamp_us.not_nil!))
        when VariantType::Binary            then VariantValue.new(as_bytes.not_nil!.dup)
        when VariantType::String            then VariantValue.new(as_str.not_nil!)
        when VariantType::Time              then VariantValue.new(as_time_of_day.not_nil!)
        when VariantType::TimestampNanos    then VariantValue.new(VariantTimestampNanos.new(as_timestamp_ns.not_nil!))
        when VariantType::TimestampNTZNanos then VariantValue.new(VariantTimestampNTZNanos.new(as_timestamp_ns.not_nil!))
        when VariantType::UUID              then VariantValue.new(as_uuid.not_nil!)
        when VariantType::Array
          arr = Array(VariantValue).new(size)
          each_element { |el| arr << el.build_value(depth + 1, budget) }
          VariantValue.new(arr)
        when VariantType::Object
          h = Hash(String, VariantValue).new(initial_capacity: size)
          each_field { |k, v| h[k] = v.build_value(depth + 1, budget) }
          VariantValue.new(h)
        else
          VariantValue.new(nil)
        end
      end

      # Serializes this `VariantRef` to canonical JSON directly from binary bytes
      # using a 4 KiB stack-buffered fast path (spilling cleanly to an off-GC
      # heap buffer for larger payloads), SWAR 8-byte string scanning/copying,
      # lookup-table integer formatting, and direct Dragonbox float formatting.
      def to_json : String
        stack = uninitialized StaticArray(UInt8, 4096)
        writer = VariantJsonWriter.new(stack.to_unsafe, 4096, @metadata, @value)
        begin
          writer.write_value(@offset, @end_offset)
          writer.to_string
        rescue OverflowError
          raise VariantError.new("The JSON of this Variant exceeds 2 GiB")
        ensure
          writer.release
        end
      end

      # Serializes this `VariantRef` to canonical JSON directly into `io`.
      def to_json(io : IO) : Nil
        stack = uninitialized StaticArray(UInt8, 4096)
        writer = VariantJsonWriter.new(stack.to_unsafe, 4096, @metadata, @value)
        begin
          writer.write_value(@offset, @end_offset)
          io.write(Slice.new(writer.buf, writer.len)) if writer.len > 0
        rescue OverflowError
          raise VariantError.new("The JSON of this Variant exceeds 2 GiB")
        ensure
          writer.release
        end
      end

      # :nodoc:
      protected def write_json_direct(io : IO) : Nil
        to_json(io)
      end

      # High-throughput direct byte-buffer JSON serializer for `VariantRef`.
      private struct VariantJsonWriter
        DIGIT_PAIRS = "00010203040506070809101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899"
        HEX_LOWER   = "0123456789abcdef"

        getter buf : UInt8*
        getter len : Int32

        @cap : Int32
        @on_heap : Bool
        @non_ascii : UInt64
        @val_ptr : UInt8*
        @meta_ptr : UInt8*
        @meta_size : Int32
        @meta_dict_size : Int32
        @meta_off_size : Int32
        @meta_offs_start : Int32
        @meta_data_start : Int32
        @depth : Int32 = 0
        @budget : Int32

        def initialize(
          @buf : UInt8*,
          @cap : Int32,
          metadata : VariantMetadata,
          value : Bytes,
        )
          @len = 0
          @on_heap = false
          @non_ascii = 0_u64
          @val_ptr = value.to_unsafe
          @budget = value.size
          @meta_ptr = metadata.bytes.to_unsafe
          @meta_size = metadata.bytes.size
          @meta_dict_size = metadata.dictionary_size
          @meta_off_size = metadata.offset_size
          @meta_offs_start = metadata.offsets_start
          @meta_data_start = metadata.data_start
        end

        def release : Nil
          if @on_heap
            LibC.free(@buf.as(Void*))
            @on_heap = false
          end
        end

        def to_string : String
          n = @len
          return "" if n == 0
          src = @buf
          if (@non_ascii & 0x8080808080808080_u64) == 0_u64
            String.new(n) do |out_buf|
              Intrinsics.memcpy(out_buf, src, n.to_u32, false)
              {n, n}
            end
          else
            String.new(n) do |out_buf|
              Intrinsics.memcpy(out_buf, src, n.to_u32, false)
              {n, 0}
            end
          end
        end

        @[AlwaysInline]
        protected def self.load_u32(p : UInt8*) : UInt32
          v = uninitialized UInt32
          Intrinsics.memcpy(pointerof(v).as(UInt8*), p, 4_u32, false)
          v
        end

        @[AlwaysInline]
        protected def self.store_u32(p : UInt8*, v : UInt32) : Nil
          Intrinsics.memcpy(p, pointerof(v).as(UInt8*), 4_u32, false)
        end

        @[AlwaysInline]
        protected def self.load_u64(p : UInt8*) : UInt64
          v = uninitialized UInt64
          Intrinsics.memcpy(pointerof(v).as(UInt8*), p, 8_u32, false)
          v
        end

        @[AlwaysInline]
        protected def self.store_u64(p : UInt8*, v : UInt64) : Nil
          Intrinsics.memcpy(p, pointerof(v).as(UInt8*), 8_u32, false)
        end

        @[AlwaysInline]
        protected def self.read_i16_le(p : UInt8*) : Int16
          {% unless flag?(:big_endian) %}
            v = uninitialized Int16
            Intrinsics.memcpy(pointerof(v).as(UInt8*), p, 2_u32, false)
            v
          {% else %}
            IO::ByteFormat::LittleEndian.decode(Int16, Slice.new(p, 2))
          {% end %}
        end

        @[AlwaysInline]
        protected def self.read_i32_le(p : UInt8*) : Int32
          {% unless flag?(:big_endian) %}
            v = uninitialized Int32
            Intrinsics.memcpy(pointerof(v).as(UInt8*), p, 4_u32, false)
            v
          {% else %}
            IO::ByteFormat::LittleEndian.decode(Int32, Slice.new(p, 4))
          {% end %}
        end

        @[AlwaysInline]
        protected def self.read_u32_le(p : UInt8*) : UInt32
          {% unless flag?(:big_endian) %}
            v = uninitialized UInt32
            Intrinsics.memcpy(pointerof(v).as(UInt8*), p, 4_u32, false)
            v
          {% else %}
            IO::ByteFormat::LittleEndian.decode(UInt32, Slice.new(p, 4))
          {% end %}
        end

        @[AlwaysInline]
        protected def self.read_i64_le(p : UInt8*) : Int64
          {% unless flag?(:big_endian) %}
            v = uninitialized Int64
            Intrinsics.memcpy(pointerof(v).as(UInt8*), p, 8_u32, false)
            v
          {% else %}
            IO::ByteFormat::LittleEndian.decode(Int64, Slice.new(p, 8))
          {% end %}
        end

        @[AlwaysInline]
        protected def self.read_u64_le(p : UInt8*) : UInt64
          {% unless flag?(:big_endian) %}
            v = uninitialized UInt64
            Intrinsics.memcpy(pointerof(v).as(UInt8*), p, 8_u32, false)
            v
          {% else %}
            IO::ByteFormat::LittleEndian.decode(UInt64, Slice.new(p, 8))
          {% end %}
        end

        @[AlwaysInline]
        protected def self.read_f32_le(p : UInt8*) : Float32
          {% unless flag?(:big_endian) %}
            v = uninitialized Float32
            Intrinsics.memcpy(pointerof(v).as(UInt8*), p, 4_u32, false)
            v
          {% else %}
            IO::ByteFormat::LittleEndian.decode(Float32, Slice.new(p, 4))
          {% end %}
        end

        @[AlwaysInline]
        protected def self.read_f64_le(p : UInt8*) : Float64
          {% unless flag?(:big_endian) %}
            v = uninitialized Float64
            Intrinsics.memcpy(pointerof(v).as(UInt8*), p, 8_u32, false)
            v
          {% else %}
            IO::ByteFormat::LittleEndian.decode(Float64, Slice.new(p, 8))
          {% end %}
        end

        @[AlwaysInline]
        protected def self.read_count(p : UInt8*) : Int32
          BinaryUtil.check_index(read_u32_le(p)).to_i32!
        end

        @[AlwaysInline]
        protected def self.read_var_uint_le(p : UInt8*, width : Int32) : UInt32
          case width
          when 1
            p[0].to_u32
          when 2
            p[0].to_u32 | (p[1].to_u32 << 8)
          when 3
            p[0].to_u32 | (p[1].to_u32 << 8) | (p[2].to_u32 << 16)
          else
            BinaryUtil.check_index(read_u32_le(p))
          end
        end

        @[AlwaysInline]
        private def ensure_space(extra : Int32) : Nil
          needed = @len + extra
          grow(needed) if needed > @cap
        end

        @[NoInline]
        private def grow(needed : Int32) : Nil
          new_cap = @cap > Int32::MAX // 2 ? Int32::MAX : @cap * 2
          new_cap = needed if new_cap < needed
          if @on_heap
            new_buf = LibC.realloc(@buf.as(Void*), LibC::SizeT.new(new_cap)).as(UInt8*)
            raise VariantError.new("Out of memory growing Variant JSON buffer to #{new_cap} bytes") if new_buf.null?
            @buf = new_buf
          else
            new_buf = LibC.malloc(LibC::SizeT.new(new_cap)).as(UInt8*)
            raise VariantError.new("Out of memory allocating Variant JSON buffer of #{new_cap} bytes") if new_buf.null?
            Intrinsics.memcpy(new_buf, @buf, @len.to_u32, false) if @len > 0
            @buf = new_buf
            @on_heap = true
          end
          @cap = new_cap
        end

        @[AlwaysInline]
        private def write_byte(b : UInt8) : Nil
          ensure_space(1)
          @buf[@len] = b
          @len += 1
        end

        @[AlwaysInline]
        private def write_ascii_literal(s : String) : Nil
          n = s.bytesize
          ensure_space(n)
          Intrinsics.memcpy(@buf + @len, s.to_unsafe, n.to_u32, false)
          @len += n
        end

        @[NoInline]
        private def write_quoted_ascii_string(s : String) : Nil
          n = s.bytesize
          ensure_space(n + 2)
          dst = @buf + @len
          dst[0] = '"'.ord.to_u8
          Intrinsics.memcpy(dst + 1, s.to_unsafe, n.to_u32, false) if n > 0
          dst[n + 1] = '"'.ord.to_u8
          @len += n + 2
        end

        @[NoInline]
        private def write_escaped_byte(b : UInt8) : Nil
          ensure_space(6)
          dst = @buf + @len
          case b
          when '"'.ord.to_u8
            dst[0] = '\\'.ord.to_u8
            dst[1] = '"'.ord.to_u8
            @len += 2
          when '\\'.ord.to_u8
            dst[0] = '\\'.ord.to_u8
            dst[1] = '\\'.ord.to_u8
            @len += 2
          when 0x08_u8
            dst[0] = '\\'.ord.to_u8
            dst[1] = 'b'.ord.to_u8
            @len += 2
          when 0x0C_u8
            dst[0] = '\\'.ord.to_u8
            dst[1] = 'f'.ord.to_u8
            @len += 2
          when 0x0A_u8
            dst[0] = '\\'.ord.to_u8
            dst[1] = 'n'.ord.to_u8
            @len += 2
          when 0x0D_u8
            dst[0] = '\\'.ord.to_u8
            dst[1] = 'r'.ord.to_u8
            @len += 2
          when 0x09_u8
            dst[0] = '\\'.ord.to_u8
            dst[1] = 't'.ord.to_u8
            @len += 2
          else
            hex = HEX_LOWER.to_unsafe
            dst[0] = '\\'.ord.to_u8
            dst[1] = 'u'.ord.to_u8
            dst[2] = '0'.ord.to_u8
            dst[3] = '0'.ord.to_u8
            dst[4] = hex[b >> 4]
            dst[5] = hex[b & 0x0F_u8]
            @len += 6
          end
        end

        # SWAR 8-byte + 4-byte RFC 8259 JSON string writer. Copies unescaped runs
        # directly while simultaneously tracking non-ASCII bytes in a local register.
        private def write_json_string(src : UInt8*, slen : Int32, prepend_comma : Bool = false, append_colon : Bool = false) : Nil
          extra_lead = prepend_comma ? 2 : 1
          extra_trail = append_colon ? 2 : 1
          ensure_space(slen + extra_lead + extra_trail)
          dst = @buf + @len
          o = 0
          if prepend_comma
            dst[0] = ','.ord.to_u8
            dst[1] = '"'.ord.to_u8
            o = 2
          else
            dst[0] = '"'.ord.to_u8
            o = 1
          end
          i = 0
          non_ascii = 0_u64

          {% unless flag?(:big_endian) %}
            limit8 = slen - 8
            while i <= limit8
              w = VariantJsonWriter.load_u64(src + i)
              x_q = w ^ 0x2222222222222222_u64
              x_s = w ^ 0x5C5C5C5C5C5C5C5C_u64
              m = (
                ((w &- 0x2020202020202020_u64) & ~w) |
                ((x_q &- 0x0101010101010101_u64) & ~x_q) |
                ((x_s &- 0x0101010101010101_u64) & ~x_s)
              ) & 0x8080808080808080_u64
              if m == 0_u64
                VariantJsonWriter.store_u64(dst + o, w)
                non_ascii |= w
                i += 8
                o += 8
              else
                idx = (m.trailing_zeros_count >> 3).to_i32
                if idx > 0
                  Intrinsics.memcpy(dst + o, src + i, idx.to_u32, false)
                  byte_mask = (1_u64 << (idx << 3)) &- 1_u64
                  non_ascii |= (w & byte_mask)
                  o += idx
                  i += idx
                end
                @len += o
                write_escaped_byte(src[i])
                i += 1
                ensure_space((slen - i) + extra_trail)
                dst = @buf + @len
                o = 0
              end
            end

            if i + 4 <= slen
              w32 = VariantJsonWriter.load_u32(src + i)
              xq32 = w32 ^ 0x22222222_u32
              xs32 = w32 ^ 0x5C5C5C5C_u32
              m32 = (
                ((w32 &- 0x20202020_u32) & ~w32) |
                ((xq32 &- 0x01010101_u32) & ~xq32) |
                ((xs32 &- 0x01010101_u32) & ~xs32)
              ) & 0x80808080_u32
              if m32 == 0_u32
                VariantJsonWriter.store_u32(dst + o, w32)
                non_ascii |= w32.to_u64
                i += 4
                o += 4
              end
            end
          {% end %}

          while i < slen
            b = src[i]
            if b < 0x20_u8 || b == '"'.ord.to_u8 || b == '\\'.ord.to_u8
              @len += o
              write_escaped_byte(b)
              i += 1
              ensure_space((slen - i) + extra_trail)
              dst = @buf + @len
              o = 0
            else
              dst[o] = b
              non_ascii |= b.to_u64
              o += 1
              i += 1
            end
          end

          @non_ascii |= non_ascii
          dst[o] = '"'.ord.to_u8
          if append_colon
            dst[o + 1] = ':'.ord.to_u8
            @len += o + 2
          else
            @len += o + 1
          end
        end

        # Fast zero-allocation signed 64-bit integer to ASCII using 200-byte pair table.
        @[AlwaysInline]
        private def write_i64(v : Int64) : Nil
          ensure_space(21)
          dst = @buf + @len
          if v >= 0_i64
            if v < 10_i64
              dst[0] = ('0'.ord + v.to_i32).to_u8
              @len += 1
              return
            elsif v < 100_i64
              pairs = DIGIT_PAIRS.to_unsafe
              idx = (v.to_i32 << 1)
              dst[0] = pairs[idx]
              dst[1] = pairs[idx + 1]
              @len += 2
              return
            elsif v < 1000_i64
              pairs = DIGIT_PAIRS.to_unsafe
              vi = v.to_i32
              q = vi // 100
              r = (vi - q * 100) << 1
              dst[0] = ('0'.ord + q).to_u8
              dst[1] = pairs[r]
              dst[2] = pairs[r + 1]
              @len += 3
              return
            end
            write_u64_general(v.to_u64!)
          else
            dst[0] = '-'.ord.to_u8
            @len += 1
            write_u64_general(0_u64 &- v.to_u64!)
          end
        end

        @[NoInline]
        private def write_u64_general(u : UInt64) : Nil
          tmp = uninitialized StaticArray(UInt8, 20)
          tp = tmp.to_unsafe
          pairs = DIGIT_PAIRS.to_unsafe
          idx = 20
          while u >= 100_u64
            q = u // 100_u64
            r = ((u &- q &* 100_u64) << 1).to_i32
            idx -= 2
            tp[idx] = pairs[r]
            tp[idx + 1] = pairs[r + 1]
            u = q
          end
          if u >= 10_u64
            r = (u << 1).to_i32
            idx -= 2
            tp[idx] = pairs[r]
            tp[idx + 1] = pairs[r + 1]
          else
            idx -= 1
            tp[idx] = ('0'.ord.to_u8 &+ u.to_u8!)
          end
          n = 20 - idx
          Intrinsics.memcpy(@buf + @len, tp + idx, n.to_u32, false)
          @len += n
        end

        # Direct Dragonbox IEEE-754 Float64 -> JSON shortest representation
        # matching Crystal's `Float::Printer.shortest` (`point_range = -3..15`)
        # byte-for-byte with zero IO / String allocation.
        @[NoInline]
        private def write_f64(v : Float64) : Nil
          unless v.finite?
            write_ascii_literal("null")
            return
          end

          ensure_space(32)
          if v.sign_bit < 0
            @buf[@len] = '-'.ord.to_u8
            @len += 1
            v = -v
          end

          if v == 0.0
            dst = @buf + @len
            dst[0] = '0'.ord.to_u8
            dst[1] = '.'.ord.to_u8
            dst[2] = '0'.ord.to_u8
            @len += 3
            return
          end

          significand, decimal_exponent = Float::Printer::Dragonbox.to_decimal(v)

          # Strip trailing decimal zeros (2 digits at a time, then 1)
          while significand.unsafe_mod(100) == 0
            significand = significand.unsafe_div(100)
            decimal_exponent += 2
          end
          if significand.unsafe_mod(10) == 0
            significand = significand.unsafe_div(10)
            decimal_exponent += 1
          end

          # Format significand digits using 2-digit lookup table
          tmp = uninitialized StaticArray(UInt8, 20)
          tp = tmp.to_unsafe
          pairs = DIGIT_PAIRS.to_unsafe
          idx = 20
          u = significand.to_u64!
          while u >= 100_u64
            q = u // 100_u64
            r = ((u &- q &* 100_u64) << 1).to_i32
            idx -= 2
            tp[idx] = pairs[r]
            tp[idx + 1] = pairs[r + 1]
            u = q
          end
          if u >= 10_u64
            r = (u << 1).to_i32
            idx -= 2
            tp[idx] = pairs[r]
            tp[idx + 1] = pairs[r + 1]
          else
            idx -= 1
            tp[idx] = ('0'.ord.to_u8 &+ u.to_u8!)
          end

          d_ptr = tp + idx
          d_len = 20 - idx
          exp = decimal_exponent + d_len
          exp_mode = exp < -3 || exp > 15
          point = exp_mode ? 1 : exp

          dst = @buf + @len
          w = 0

          # Integer part
          if decimal_exponent > 0 && !exp_mode
            Intrinsics.memcpy(dst, d_ptr, d_len.to_u32, false)
            w += d_len
            zeros = decimal_exponent
            while zeros > 0
              dst[w] = '0'.ord.to_u8
              w += 1
              zeros -= 1
            end
            d_len = 0
          elsif point > 0
            Intrinsics.memcpy(dst, d_ptr, point.to_u32, false)
            w += point
            d_ptr += point
            d_len -= point
          else
            dst[w] = '0'.ord.to_u8
            w += 1
          end

          # Fractional part (always written to match Float#to_s)
          dst[w] = '.'.ord.to_u8
          w += 1
          if point < 0
            zeros = -point
            while zeros > 0
              dst[w] = '0'.ord.to_u8
              w += 1
              zeros -= 1
            end
          end
          if d_len > 0
            Intrinsics.memcpy(dst + w, d_ptr, d_len.to_u32, false)
            w += d_len
          else
            dst[w] = '0'.ord.to_u8
            w += 1
          end

          @len += w

          if exp_mode
            write_byte('e'.ord.to_u8)
            write_byte('+'.ord.to_u8) if exp > 0
            write_i64((exp - 1).to_i64)
          end
        end

        @[AlwaysInline]
        private def check_bounds(offset : Int32, end_offset : Int32, payload_bytes : Int32) : Nil
          if payload_bytes > end_offset - offset - 1
            raise VariantError.new("Truncated Variant value at offset #{offset} (need #{payload_bytes} payload bytes)")
          end
        end

        @[AlwaysInline]
        private def enter : Nil
          @depth += 1
          raise VariantError.new("Variant is nested deeper than #{MAX_DEPTH} levels") if @depth > MAX_DEPTH
        end

        # Each value occupies bytes of its own, so spending more than the buffer
        # holds means that corrupt offsets make children overlap.
        @[AlwaysInline]
        private def spend(bytes : Int32) : Nil
          @budget -= bytes
          raise VariantError.new("Corrupt Variant with overlapping values") if @budget < 0
        end

        def write_value(offset : Int32, end_offset : Int32) : Nil
          raise VariantError.new("Empty Variant value at offset #{offset}") if offset >= end_offset
          spend(1)
          val_ptr = @val_ptr
          hb = val_ptr[offset]
          bt = hb & 0x03_u8
          vh = hb >> 2

          case bt
          when BasicType::ShortString.value
            slen = vh.to_i32
            check_bounds(offset, end_offset, slen)
            spend(slen)
            write_json_string(val_ptr + offset + 1, slen)
          when BasicType::Primitive.value
            case vh
            when PrimitiveType::Null.value
              ensure_space(4)
              dst = @buf + @len
              dst[0] = 'n'.ord.to_u8
              dst[1] = 'u'.ord.to_u8
              dst[2] = 'l'.ord.to_u8
              dst[3] = 'l'.ord.to_u8
              @len += 4
            when PrimitiveType::BooleanTrue.value
              ensure_space(4)
              dst = @buf + @len
              dst[0] = 't'.ord.to_u8
              dst[1] = 'r'.ord.to_u8
              dst[2] = 'u'.ord.to_u8
              dst[3] = 'e'.ord.to_u8
              @len += 4
            when PrimitiveType::BooleanFalse.value
              ensure_space(5)
              dst = @buf + @len
              dst[0] = 'f'.ord.to_u8
              dst[1] = 'a'.ord.to_u8
              dst[2] = 'l'.ord.to_u8
              dst[3] = 's'.ord.to_u8
              dst[4] = 'e'.ord.to_u8
              @len += 5
            when PrimitiveType::Int8.value
              check_bounds(offset, end_offset, 1)
              write_i64(val_ptr[offset + 1].to_i8!.to_i64)
            when PrimitiveType::Int16.value
              check_bounds(offset, end_offset, 2)
              write_i64(VariantJsonWriter.read_i16_le(val_ptr + offset + 1).to_i64)
            when PrimitiveType::Int32.value
              check_bounds(offset, end_offset, 4)
              write_i64(VariantJsonWriter.read_i32_le(val_ptr + offset + 1).to_i64)
            when PrimitiveType::Int64.value
              check_bounds(offset, end_offset, 8)
              write_i64(VariantJsonWriter.read_i64_le(val_ptr + offset + 1))
            when PrimitiveType::Float.value
              check_bounds(offset, end_offset, 4)
              write_f64(VariantJsonWriter.read_f32_le(val_ptr + offset + 1).to_f64)
            when PrimitiveType::Double.value
              check_bounds(offset, end_offset, 8)
              write_f64(VariantJsonWriter.read_f64_le(val_ptr + offset + 1))
            when PrimitiveType::String.value
              check_bounds(offset, end_offset, 4)
              slen = VariantJsonWriter.read_count(val_ptr + offset + 1)
              check_bounds(offset + 4, end_offset, slen)
              spend(slen)
              write_json_string(val_ptr + offset + 5, slen)
            when PrimitiveType::Decimal4.value
              check_bounds(offset, end_offset, 5)
              scale = val_ptr[offset + 1]
              unscaled = VariantJsonWriter.read_i32_le(val_ptr + offset + 2).to_i128
              write_ascii_literal(VariantRef.decimal(unscaled, scale).to_s)
            when PrimitiveType::Decimal8.value
              check_bounds(offset, end_offset, 9)
              scale = val_ptr[offset + 1]
              unscaled = VariantJsonWriter.read_i64_le(val_ptr + offset + 2).to_i128
              write_ascii_literal(VariantRef.decimal(unscaled, scale).to_s)
            when PrimitiveType::Decimal16.value
              check_bounds(offset, end_offset, 17)
              scale = val_ptr[offset + 1]
              lo = VariantJsonWriter.read_u64_le(val_ptr + offset + 2).to_u128
              hi = VariantJsonWriter.read_u64_le(val_ptr + offset + 10).to_u128
              unscaled = ((hi << 64) | lo).to_i128!
              write_ascii_literal(VariantRef.decimal(unscaled, scale).to_s)
            when PrimitiveType::Date.value
              check_bounds(offset, end_offset, 4)
              days = VariantJsonWriter.read_i32_le(val_ptr + offset + 1)
              write_quoted_ascii_string(VariantDate.new(days).to_s)
            when PrimitiveType::Timestamp.value
              check_bounds(offset, end_offset, 8)
              us = VariantJsonWriter.read_i64_le(val_ptr + offset + 1)
              write_quoted_ascii_string(VariantTimestamp.new(us).to_s)
            when PrimitiveType::TimestampNTZ.value
              check_bounds(offset, end_offset, 8)
              us = VariantJsonWriter.read_i64_le(val_ptr + offset + 1)
              write_quoted_ascii_string(VariantTimestampNTZ.new(us).to_s)
            when PrimitiveType::Binary.value
              check_bounds(offset, end_offset, 4)
              blen = VariantJsonWriter.read_count(val_ptr + offset + 1)
              check_bounds(offset + 4, end_offset, blen)
              spend(blen)
              write_quoted_ascii_string(Base64.strict_encode(Slice.new(val_ptr + offset + 5, blen)))
            when PrimitiveType::Time.value
              check_bounds(offset, end_offset, 8)
              write_quoted_ascii_string(VariantTime.new(VariantJsonWriter.read_i64_le(val_ptr + offset + 1)).to_s)
            when PrimitiveType::TimestampNanos.value
              check_bounds(offset, end_offset, 8)
              write_quoted_ascii_string(VariantTimestampNanos.new(VariantJsonWriter.read_i64_le(val_ptr + offset + 1)).to_s)
            when PrimitiveType::TimestampNTZNanos.value
              check_bounds(offset, end_offset, 8)
              write_quoted_ascii_string(VariantTimestampNTZNanos.new(VariantJsonWriter.read_i64_le(val_ptr + offset + 1)).to_s)
            when PrimitiveType::UUID.value
              check_bounds(offset, end_offset, 16)
              write_quoted_ascii_string(::UUID.new(Slice.new(val_ptr + offset + 1, 16)).to_s)
            else
              raise VariantError.new("Unsupported Variant primitive type ID: #{vh}")
            end
          when BasicType::Object.value
            off_width = ((vh & 0x03_u8) + 1).to_i32
            fid_width = (((vh >> 2) & 0x03_u8) + 1).to_i32
            is_large = (vh & 0x10_u8) != 0_u8

            pos = offset + 1
            num_elements = if is_large
                             if pos + 4 > end_offset
                               raise VariantError.new("Truncated Variant object header at offset #{offset}")
                             end
                             n = VariantJsonWriter.read_count(val_ptr + pos)
                             pos += 4
                             n
                           else
                             if pos + 1 > end_offset
                               raise VariantError.new("Truncated Variant object header at offset #{offset}")
                             end
                             n = val_ptr[pos].to_i32
                             pos += 1
                             n
                           end

            fids_start = pos
            if num_elements.to_i64 * fid_width + (num_elements.to_i64 + 1) * off_width > end_offset - pos
              raise VariantError.new("Truncated Variant object header at offset #{offset}")
            end
            offs_start = fids_start + num_elements * fid_width
            vals_start = offs_start + (num_elements + 1) * off_width

            enter
            write_byte('{'.ord.to_u8)

            if num_elements > 0
              if fid_width == 1 && off_width == 1 && @meta_off_size == 1
                meta_ptr = @meta_ptr
                meta_offs = @meta_offs_start
                meta_data = @meta_data_start
                meta_dict_size = @meta_dict_size
                meta_size = @meta_size

                total_off = val_ptr[offs_start + num_elements].to_i32
                if total_off > end_offset - vals_start
                  raise VariantError.new("Corrupt Variant object value size #{total_off}")
                end
                obj_val_end = vals_start + total_off

                i = 0
                while i < num_elements
                  fid = val_ptr[fids_start + i].to_i32
                  if fid >= meta_dict_size
                    raise VariantError.new("VariantMetadata field_id #{fid} out of range 0...#{meta_dict_size}")
                  end
                  ks = meta_ptr[meta_offs + fid].to_i32
                  ke = meta_ptr[meta_offs + fid + 1].to_i32
                  if ke < ks || ke > meta_size - meta_data
                    raise VariantError.new("Corrupt VariantMetadata string offsets [#{ks}, #{ke})")
                  end
                  write_json_string(meta_ptr + meta_data + ks, ke - ks, prepend_comma: i > 0, append_colon: true)

                  cur_off = val_ptr[offs_start + i].to_i32
                  if cur_off >= total_off
                    raise VariantError.new("Corrupt Variant child offset #{cur_off} >= #{total_off}")
                  end
                  write_value(vals_start + cur_off, obj_val_end)
                  i += 1
                end
              else
                meta_ptr = @meta_ptr
                meta_offs = @meta_offs_start
                meta_data = @meta_data_start
                meta_off_size = @meta_off_size
                meta_dict_size = @meta_dict_size
                meta_size = @meta_size

                total_off = VariantJsonWriter.read_var_uint_le(val_ptr + offs_start + num_elements * off_width, off_width).to_i32
                if total_off > end_offset - vals_start
                  raise VariantError.new("Corrupt Variant object value size #{total_off}")
                end
                obj_val_end = vals_start + total_off

                i = 0
                while i < num_elements
                  fid = VariantJsonWriter.read_var_uint_le(val_ptr + fids_start + i * fid_width, fid_width).to_i32
                  if fid >= meta_dict_size
                    raise VariantError.new("VariantMetadata field_id #{fid} out of range 0...#{meta_dict_size}")
                  end
                  off_pos = meta_offs + fid * meta_off_size
                  ks = VariantJsonWriter.read_var_uint_le(meta_ptr + off_pos, meta_off_size).to_i32
                  ke = VariantJsonWriter.read_var_uint_le(meta_ptr + off_pos + meta_off_size, meta_off_size).to_i32
                  if ke < ks || ke > meta_size - meta_data
                    raise VariantError.new("Corrupt VariantMetadata string offsets [#{ks}, #{ke})")
                  end
                  write_json_string(meta_ptr + meta_data + ks, ke - ks, prepend_comma: i > 0, append_colon: true)

                  cur_off = VariantJsonWriter.read_var_uint_le(val_ptr + offs_start + i * off_width, off_width).to_i32
                  if cur_off >= total_off
                    raise VariantError.new("Corrupt Variant child offset #{cur_off} >= #{total_off}")
                  end
                  write_value(vals_start + cur_off, obj_val_end)
                  i += 1
                end
              end
            end

            write_byte('}'.ord.to_u8)
            @depth -= 1
          else
            # BasicType::Array
            off_width = ((vh & 0x03_u8) + 1).to_i32
            is_large = (vh & 0x04_u8) != 0_u8

            pos = offset + 1
            num_elements = if is_large
                             if pos + 4 > end_offset
                               raise VariantError.new("Truncated Variant array header at offset #{offset}")
                             end
                             n = VariantJsonWriter.read_count(val_ptr + pos)
                             pos += 4
                             n
                           else
                             if pos + 1 > end_offset
                               raise VariantError.new("Truncated Variant array header at offset #{offset}")
                             end
                             n = val_ptr[pos].to_i32
                             pos += 1
                             n
                           end

            offs_start = pos
            if (num_elements.to_i64 + 1) * off_width > end_offset - pos
              raise VariantError.new("Truncated Variant array header at offset #{offset}")
            end
            vals_start = offs_start + (num_elements + 1) * off_width

            enter

            write_byte('['.ord.to_u8)

            if num_elements > 0
              if off_width == 1
                cur_off = val_ptr[offs_start].to_i32
                i = 0
                while i < num_elements
                  write_byte(','.ord.to_u8) if i > 0
                  next_off = val_ptr[offs_start + i + 1].to_i32
                  if next_off < cur_off || next_off > end_offset - vals_start
                    raise VariantError.new("Corrupt Variant child offsets [#{cur_off}, #{next_off})")
                  end
                  c_start = vals_start + cur_off
                  c_end = vals_start + next_off
                  write_value(c_start, c_end)
                  cur_off = next_off
                  i += 1
                end
              else
                cur_off = VariantJsonWriter.read_var_uint_le(val_ptr + offs_start, off_width).to_i32
                i = 0
                while i < num_elements
                  write_byte(','.ord.to_u8) if i > 0
                  next_off = VariantJsonWriter.read_var_uint_le(val_ptr + offs_start + (i + 1) * off_width, off_width).to_i32
                  if next_off < cur_off || next_off > end_offset - vals_start
                    raise VariantError.new("Corrupt Variant child offsets [#{cur_off}, #{next_off})")
                  end
                  c_start = vals_start + cur_off
                  c_end = vals_start + next_off
                  write_value(c_start, c_end)
                  cur_off = next_off
                  i += 1
                end
              end
            end

            write_byte(']'.ord.to_u8)
            @depth -= 1
          end
        end
      end

      # Streams this `VariantRef` into a `JSON::Builder`.
      #
      # ```
      # blob = Arrow::Variant::VariantEncoder.encode_json_blob(%({"k":[1,true]}))
      # ref = Arrow::Variant::VariantRef.from_blob(blob)
      # json = JSON.build { |jb| ref.write_json(jb) }
      # puts json # => {"k":[1,true]}
      # ```
      def write_json(jb : JSON::Builder) : Nil
        budget = @end_offset - @offset
        write_json(jb, 0, pointerof(budget))
      end

      protected def write_json(jb : JSON::Builder, depth : Int32, budget : Pointer(Int32)) : Nil
        visit(depth, budget)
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
        when VariantType::Time
          jb.string(as_time_of_day.not_nil!.to_s)
        when VariantType::TimestampNanos
          jb.string(VariantTimestampNanos.new(as_timestamp_ns.not_nil!).to_s)
        when VariantType::TimestampNTZNanos
          jb.string(VariantTimestampNTZNanos.new(as_timestamp_ns.not_nil!).to_s)
        when VariantType::UUID
          jb.string(as_uuid.not_nil!.to_s)
        when VariantType::Array
          jb.array do
            each_element { |el| el.write_json(jb, depth + 1, budget) }
          end
        when VariantType::Object
          jb.object do
            each_field do |k, v|
              jb.field(k) { v.write_json(jb, depth + 1, budget) }
            end
          end
        end
      end

      @[AlwaysInline]
      private def check_bounds(payload_bytes : Int32) : Nil
        if payload_bytes > @end_offset - @offset - 1
          raise VariantError.new("Truncated Variant value at offset #{@offset} (need #{payload_bytes} payload bytes)")
        end
      end

      # Validated 4-byte length prefix of a long string or binary value.
      @[AlwaysInline]
      private def long_length : Int32
        check_bounds(4)
        len = BinaryUtil.read_uint_le(@value, @offset + 1, 4).to_i32
        if len > @end_offset - @offset - 5
          raise VariantError.new("Truncated Variant value at offset #{@offset} (need #{len} payload bytes)")
        end
        len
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
        if num_elements.to_i64 * fid_width + (num_elements.to_i64 + 1) * off_width > @end_offset - pos
          raise VariantError.new("Truncated Variant object header at offset #{@offset}")
        end
        offs_start = fids_start + num_elements * fid_width
        vals_start = offs_start + (num_elements + 1) * off_width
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
        if (num_elements.to_i64 + 1) * off_width > @end_offset - pos
          raise VariantError.new("Truncated Variant array header at offset #{@offset}")
        end
        vals_start = offs_start + (num_elements + 1) * off_width
        {num_elements, off_width, offs_start, vals_start}
      end

      @[AlwaysInline]
      private def object_child_at_offset(
        offs_start : Int32,
        vals_start : Int32,
        off_width : Int32,
        num_elements : Int32,
        idx : Int32,
      ) : VariantRef
        s_off = BinaryUtil.read_uint_le(@value, offs_start + idx * off_width, off_width).to_i32
        total_off = BinaryUtil.read_uint_le(@value, offs_start + num_elements * off_width, off_width).to_i32
        if s_off >= total_off || total_off > @end_offset - vals_start
          raise VariantError.new("Corrupt Variant child offset #{s_off} (value region size #{total_off})")
        end
        c_start = vals_start + s_off
        obj_val_end = vals_start + total_off
        VariantRef.new(@metadata, @value, c_start, obj_val_end)
      end

      @[AlwaysInline]
      private def child_at_offset(offs_start : Int32, vals_start : Int32, off_width : Int32, idx : Int32) : VariantRef
        s_off = BinaryUtil.read_uint_le(@value, offs_start + idx * off_width, off_width).to_i32
        e_off = BinaryUtil.read_uint_le(@value, offs_start + (idx + 1) * off_width, off_width).to_i32
        if e_off < s_off || e_off > @end_offset - vals_start
          raise VariantError.new("Corrupt Variant child offsets [#{s_off}, #{e_off})")
        end
        c_start = vals_start + s_off
        c_end = vals_start + e_off
        VariantRef.new(@metadata, @value, c_start, c_end)
      end
    end
  end
end
