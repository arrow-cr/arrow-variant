require "arrow-array"

# Apache Arrow for Crystal namespace.
module Arrow
  # Pure-Crystal implementation of the Parquet / Apache Iceberg v3 Binary
  # `Variant` specification, zero-copy `VariantRef` navigation, columnar
  # subcolumn shredding with zone-map pruning, and lossless reconstruction.
  #
  # ```
  # require "arrow-variant"
  #
  # blob = Arrow::Variant::VariantEncoder.encode_json_blob(%({"user":{"id":7,"name":"ada"}}))
  # ref = Arrow::Variant::VariantRef.from_blob(blob)
  # puts ref.get_path("$.user.id").try(&.as_i64) # => 7
  # puts ref.to_json
  # ```
  module Variant
    # Binary Variant specification version supported by this implementation (`1`).
    VERSION = 1_u8

    # Raised when encoding, decoding, or validating malformed Binary Variant buffers.
    #
    # ```
    # begin
    #   Arrow::Variant::VariantMetadata.new(Bytes.empty)
    # rescue ex : Arrow::Variant::VariantError
    #   puts ex.message
    # end
    # ```
    class VariantError < Arrow::Error
    end

    # :nodoc:
    # Low-level unsigned little-endian variable-width (1..4 byte) integer helpers
    # shared by `VariantMetadata`, `VariantEncoder`, and `VariantRef`.
    module BinaryUtil
      extend self

      @[AlwaysInline]
      def byte_width_for(max_value : UInt32) : Int32
        if max_value <= 0xFF_u32
          1
        elsif max_value <= 0xFFFF_u32
          2
        elsif max_value <= 0xFF_FFFF_u32
          3
        else
          4
        end
      end

      @[AlwaysInline]
      def read_uint_le(bytes : Bytes, offset : Int32, width : Int32) : UInt32
        if offset < 0 || offset + width > bytes.size
          raise VariantError.new("Truncated Variant buffer at offset #{offset} (need #{width} bytes, size #{bytes.size})")
        end
        p = bytes.to_unsafe + offset
        case width
        when 1
          p[0].to_u32
        when 2
          p[0].to_u32 | (p[1].to_u32 << 8)
        when 3
          p[0].to_u32 | (p[1].to_u32 << 8) | (p[2].to_u32 << 16)
        when 4
          check_index(p[0].to_u32 | (p[1].to_u32 << 8) | (p[2].to_u32 << 16) | (p[3].to_u32 << 24))
        else
          raise VariantError.new("Invalid Variant integer width: #{width}")
        end
      end

      # Counts, IDs, and offsets beyond `Int32` cannot refer into a `Bytes` buffer.
      @[AlwaysInline]
      def check_index(value : UInt32) : UInt32
        raise VariantError.new("Variant size or offset #{value} exceeds the buffer") if value > Int32::MAX.to_u32!
        value
      end

      @[AlwaysInline]
      def write_uint_le_ptr(ptr : Pointer(UInt8), value : UInt32, width : Int32) : Pointer(UInt8)
        case width
        when 1
          ptr[0] = (value & 0xFF_u32).to_u8
          ptr + 1
        when 2
          ptr[0] = (value & 0xFF_u32).to_u8
          ptr[1] = ((value >> 8) & 0xFF_u32).to_u8
          ptr + 2
        when 3
          ptr[0] = (value & 0xFF_u32).to_u8
          ptr[1] = ((value >> 8) & 0xFF_u32).to_u8
          ptr[2] = ((value >> 16) & 0xFF_u32).to_u8
          ptr + 3
        else
          ptr[0] = (value & 0xFF_u32).to_u8
          ptr[1] = ((value >> 8) & 0xFF_u32).to_u8
          ptr[2] = ((value >> 16) & 0xFF_u32).to_u8
          ptr[3] = ((value >> 24) & 0xFF_u32).to_u8
          ptr + 4
        end
      end

      @[AlwaysInline]
      def write_uint_le(io : IO, value : UInt32, width : Int32) : Nil
        case width
        when 1
          io.write_byte((value & 0xFF_u32).to_u8)
        when 2
          io.write_byte((value & 0xFF_u32).to_u8)
          io.write_byte(((value >> 8) & 0xFF_u32).to_u8)
        when 3
          io.write_byte((value & 0xFF_u32).to_u8)
          io.write_byte(((value >> 8) & 0xFF_u32).to_u8)
          io.write_byte(((value >> 16) & 0xFF_u32).to_u8)
        when 4
          io.write_byte((value & 0xFF_u32).to_u8)
          io.write_byte(((value >> 8) & 0xFF_u32).to_u8)
          io.write_byte(((value >> 16) & 0xFF_u32).to_u8)
          io.write_byte(((value >> 24) & 0xFF_u32).to_u8)
        else
          raise VariantError.new("Invalid Variant integer width: #{width}")
        end
      end

      # Unsigned lexicographical byte comparison matching UTF-8 codepoint order.
      @[AlwaysInline]
      def compare_bytes(a : Bytes, b : Bytes) : Int32
        min_len = Math.min(a.size, b.size)
        if min_len > 0
          cmp = LibC.memcmp(a.to_unsafe.as(Void*), b.to_unsafe.as(Void*), min_len.to_u64)
          return cmp < 0 ? -1 : 1 if cmp != 0
        end
        a.size <=> b.size
      end
    end

    # Spec-compliant Parquet / Apache Iceberg v3 Binary Variant v1 Metadata.
    #
    # Binary layout:
    # - `header` (1 byte):
    #   - bits 0..3: `version` (1)
    #   - bit 4: `sorted_strings` (1 = dictionary sorted & unique in UTF-8 order)
    #   - bit 5: reserved (0)
    #   - bits 6..7: `offset_size_minus_one` (0..3 => 1..4 byte little-endian offsets)
    # - `dictionary_size`: `offset_size` bytes unsigned LE (`N`)
    # - `offsets`: `(N + 1)` integers of `offset_size` bytes unsigned LE
    # - `string_data`: concatenated UTF-8 bytes of all `N` field names
    #
    # Operates zero-copy directly over the raw `Bytes` slice with O(log N)
    # zero-allocation binary search when `sorted_strings?` is true.
    #
    # ```
    # meta = Arrow::Variant::VariantMetadata.build(["zeta", "alpha", "beta", "alpha"])
    # puts meta.size                  # => 3
    # puts meta.field_names           # => ["alpha", "beta", "zeta"]
    # puts meta.find_field_id("beta") # => 1
    # ```
    struct VariantMetadata
      # Canonical 3-byte empty v1 metadata (version=1, sorted_strings=1, offset_size=1, dict_size=0, offset[0]=0).
      EMPTY_BYTES = Bytes[0x11_u8, 0x00_u8, 0x00_u8]

      # Raw Binary Variant v1 metadata bytes.
      getter bytes : Bytes
      # Specification version extracted from header bits 0..3 (always `VERSION`).
      getter version : UInt8
      # Whether dictionary entries are guaranteed unique and sorted in UTF-8 byte order.
      getter? sorted_strings : Bool
      # Byte width (`1..4`) of little-endian unsigned offsets in `#bytes`.
      getter offset_size : Int32
      # Number of field names stored in the dictionary.
      getter dictionary_size : Int32
      # Byte offset in `#bytes` where the `(dictionary_size + 1)` offset table begins.
      getter offsets_start : Int32
      # Byte offset in `#bytes` where the concatenated UTF-8 field name bytes begin.
      getter data_start : Int32

      # Returns the canonical empty v1 `VariantMetadata` with zero dictionary entries.
      def self.empty : VariantMetadata
        new(EMPTY_BYTES)
      end

      # Builds a v1 metadata buffer from an already-sorted, unique array of field names.
      def self.build_presorted(list : Array(String)) : VariantMetadata
        return empty if list.empty?

        total_str_bytes = 0_u64
        list.each { |s| total_str_bytes += s.bytesize.to_u64 }
        max_num = Math.max(list.size.to_u64, total_str_bytes)
        if max_num > UInt32::MAX.to_u64
          raise VariantError.new("VariantMetadata exceeds 4 GiB offset limit")
        end

        offset_size = BinaryUtil.byte_width_for(max_num.to_u32)
        header = VERSION | 0x10_u8 | (((offset_size - 1).to_u8 & 0x03_u8) << 6)
        buf_size = 1 + offset_size + (list.size + 1) * offset_size + total_str_bytes.to_i32
        buf = Bytes.new(buf_size)
        p = buf.to_unsafe
        p[0] = header
        p += 1
        p = BinaryUtil.write_uint_le_ptr(p, list.size.to_u32, offset_size)
        cur = 0_u32
        p = BinaryUtil.write_uint_le_ptr(p, cur, offset_size)
        list.each do |s|
          cur += s.bytesize.to_u32
          p = BinaryUtil.write_uint_le_ptr(p, cur, offset_size)
        end
        list.each do |s|
          sz = s.bytesize
          if sz > 0
            p.copy_from(s.to_unsafe, sz)
            p += sz
          end
        end
        new(buf)
      end

      # Builds a canonical sorted, deduplicated v1 metadata buffer from `names`.
      def self.build(names : Enumerable(String), sorted : Bool = true) : VariantMetadata
        list = if sorted
                 set = Set(String).new
                 names.each { |n| set.add(n) }
                 arr = set.to_a
                 arr.sort! { |a, b| BinaryUtil.compare_bytes(a.to_slice, b.to_slice) }
                 arr
               else
                 names.to_a
               end
        return empty if list.empty?

        total_str_bytes = 0_u64
        list.each { |s| total_str_bytes += s.bytesize.to_u64 }
        max_num = Math.max(list.size.to_u64, total_str_bytes)
        if max_num > UInt32::MAX.to_u64
          raise VariantError.new("VariantMetadata exceeds 4 GiB offset limit")
        end

        offset_size = BinaryUtil.byte_width_for(max_num.to_u32)
        header = VERSION | (sorted ? 0x10_u8 : 0x00_u8) | (((offset_size - 1).to_u8 & 0x03_u8) << 6)
        buf_size = 1 + offset_size + (list.size + 1) * offset_size + total_str_bytes.to_i32
        io = IO::Memory.new(buf_size)
        io.write_byte(header)
        BinaryUtil.write_uint_le(io, list.size.to_u32, offset_size)

        cur = 0_u32
        BinaryUtil.write_uint_le(io, cur, offset_size)
        list.each do |s|
          cur += s.bytesize.to_u32
          BinaryUtil.write_uint_le(io, cur, offset_size)
        end
        list.each { |s| io.write(s.to_slice) }
        new(io.to_slice)
      end

      # Parses and validates a raw Binary Variant v1 metadata buffer zero-copy.
      #
      # Raises `VariantError` if the buffer is truncated or declares an unsupported version.
      def initialize(@bytes : Bytes)
        sz = @bytes.size
        raise VariantError.new("Empty VariantMetadata buffer") if sz < 3
        p = @bytes.to_unsafe
        header = p[0]
        @version = header & 0x0F_u8
        unless @version == VERSION
          raise VariantError.new("Unsupported VariantMetadata version: #{@version}")
        end
        @sorted_strings = (header & 0x10_u8) != 0_u8
        @offset_size = (((header >> 6) & 0x03_u8) + 1).to_i32
        if @offset_size == 1
          dict_size = p[1].to_i32
          @dictionary_size = dict_size
          @offsets_start = 2
          data_start = 3 + dict_size
          @data_start = data_start
          if data_start > sz
            raise VariantError.new("Truncated VariantMetadata offsets table")
          end
          total_data = p[2 + dict_size].to_i32
          if data_start + total_data > sz
            raise VariantError.new("Truncated VariantMetadata string data")
          end
        else
          @dictionary_size = BinaryUtil.read_uint_le(@bytes, 1, @offset_size).to_i32
          @offsets_start = 1 + @offset_size
          data_start = @offsets_start.to_i64 + (@dictionary_size.to_i64 + 1) * @offset_size
          if data_start > sz
            raise VariantError.new("Truncated VariantMetadata offsets table")
          end
          @data_start = data_start.to_i32
          total_data = BinaryUtil.read_uint_le(@bytes, @offsets_start + @dictionary_size * @offset_size, @offset_size).to_i32
          if total_data > sz - @data_start
            raise VariantError.new("Truncated VariantMetadata string data")
          end
        end
      end

      # Returns `true` when the metadata dictionary contains no field names.
      def empty? : Bool
        @dictionary_size == 0
      end

      # Returns the number of field names in the dictionary (same as `#dictionary_size`).
      def size : Int32
        @dictionary_size
      end

      # Returns a zero-copy UTF-8 `Bytes` slice for field ID `field_id`.
      @[AlwaysInline]
      def field_name_bytes(field_id : Int32) : Bytes
        if field_id < 0 || field_id >= @dictionary_size
          raise VariantError.new("VariantMetadata field_id #{field_id} out of range 0...#{@dictionary_size}")
        end
        off_pos = @offsets_start + field_id * @offset_size
        s_off = BinaryUtil.read_uint_le(@bytes, off_pos, @offset_size).to_i32
        e_off = BinaryUtil.read_uint_le(@bytes, off_pos + @offset_size, @offset_size).to_i32
        if e_off < s_off || e_off > @bytes.size - @data_start
          raise VariantError.new("Corrupt VariantMetadata string offsets [#{s_off}, #{e_off})")
        end
        @bytes[@data_start + s_off, e_off - s_off]
      end

      # Returns the field name `String` for `field_id`.
      def field_name(field_id : Int32) : String
        String.new(field_name_bytes(field_id))
      end

      # Looks up `name` in the metadata dictionary with zero heap allocation.
      # Uses O(log N) binary search when `sorted_strings?` is true, or linear scan otherwise.
      def find_field_id(name : String) : Int32?
        find_field_id(name.to_slice)
      end

      # Looks up UTF-8 `target` bytes in the metadata dictionary with zero heap allocation.
      #
      # Uses O(log N) binary search when `sorted_strings?` is true, or linear scan otherwise.
      def find_field_id(target : Bytes) : Int32?
        dict_size = @dictionary_size
        return nil if dict_size == 0
        tptr = target.to_unsafe
        tlen = target.size
        if @sorted_strings
          if @offset_size == 1
            p = @bytes.to_unsafe
            offs_start = @offsets_start
            data_base = p + @data_start
            t0 = tlen > 0 ? tptr[0] : 0_u8
            lo = 0
            hi = dict_size - 1
            while lo <= hi
              mid = lo + ((hi - lo) >> 1)
              ks = p[offs_start + mid].to_i32
              ke = p[offs_start + mid + 1].to_i32
              klen = ke - ks
              if klen < 0 || @data_start + ke > @bytes.size
                raise VariantError.new("Corrupt VariantMetadata string offsets [#{ks}, #{ke})")
              end
              kp = data_base + ks
              min_len = klen < tlen ? klen : tlen
              cmp = if min_len > 0
                      k0 = kp[0]
                      if k0 != t0
                        k0 < t0 ? -1 : 1
                      elsif min_len > 1
                        c = LibC.memcmp((kp + 1).as(Void*), (tptr + 1).as(Void*), (min_len - 1).to_u64)
                        c == 0 ? (klen <=> tlen) : (c < 0 ? -1 : 1)
                      else
                        klen <=> tlen
                      end
                    else
                      klen <=> tlen
                    end
              if cmp == 0
                return mid
              elsif cmp < 0
                lo = mid + 1
              else
                hi = mid - 1
              end
            end
            return nil
          end

          lo = 0
          hi = dict_size - 1
          while lo <= hi
            mid = lo + ((hi - lo) >> 1)
            cmp = BinaryUtil.compare_bytes(field_name_bytes(mid), target)
            if cmp == 0
              return mid
            elsif cmp < 0
              lo = mid + 1
            else
              hi = mid - 1
            end
          end
          nil
        else
          dict_size.times do |i|
            return i if BinaryUtil.compare_bytes(field_name_bytes(i), target) == 0
          end
          nil
        end
      end

      # Returns an array of all field names in dictionary ID order (`0...size`).
      def field_names : Array(String)
        Array(String).new(@dictionary_size) { |i| field_name(i) }
      end
    end
  end
end
