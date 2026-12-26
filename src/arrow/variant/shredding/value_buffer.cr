require "../metadata"
require "../encoder"

module Arrow
  module Variant
    # Growable buffer that assembles binary Variant values. A container is written
    # by appending its children first and then wrapping them.
    #
    # :nodoc:
    class ValueBuffer
      # A finished child of an object: its field ID and the bytes it takes in the buffer.
      record Entry, field_id : Int32, start : Int32, size : Int32

      getter size : Int32 = 0

      @bytes : Pointer(UInt8)
      @capacity : Int32

      def initialize(@capacity : Int32 = 256)
        @bytes = GC.malloc_atomic(@capacity).as(Pointer(UInt8))
      end

      # Drops everything from `size` on.
      def truncate(size : Int32) : Nil
        @size = size
      end

      # Bytes from `start` to the end. Valid until the next write.
      def slice(start : Int32 = 0) : Bytes
        Bytes.new(@bytes + start, @size - start, read_only: true)
      end

      # Makes room for `count` more bytes and returns where they go.
      @[AlwaysInline]
      private def reserve(count : Int32) : Pointer(UInt8)
        grow(count) if count > @capacity - @size
        target = @bytes + @size
        @size += count
        target
      end

      @[NoInline]
      private def grow(count : Int32) : Nil
        needed = @size.to_i64 + count
        raise VariantError.new("Variant value exceeds 2 GiB") if needed > Int32::MAX
        capacity = Math.min(Math.max(needed, @capacity.to_i64 * 2), Int32::MAX.to_i64).to_i32
        grown = GC.malloc_atomic(capacity).as(Pointer(UInt8))
        grown.copy_from(@bytes, @size)
        @bytes = grown
        @capacity = capacity
      end

      def write(bytes : Bytes) : Nil
        reserve(bytes.size).copy_from(bytes.to_unsafe, bytes.size)
      end

      def write_header(type : PrimitiveType) : Nil
        reserve(1).value = type.value << 2
      end

      # Writes a primitive of fixed width.
      @[AlwaysInline]
      def write_fixed(type : PrimitiveType, value : Int8 | Int16 | Int32 | Int64 | Float32 | Float64) : Nil
        target = reserve(1 + sizeof(typeof(value)))
        target.value = type.value << 2
        IO::ByteFormat::LittleEndian.encode(value, Bytes.new(target + 1, sizeof(typeof(value))))
      end

      def write_string(bytes : Bytes) : Nil
        if bytes.size <= VariantEncoder::SHORT_STRING_MAX_BYTES
          target = reserve(1 + bytes.size)
          target.value = (bytes.size.to_u8 << 2) | BasicType::ShortString.value
          (target + 1).copy_from(bytes.to_unsafe, bytes.size)
        else
          write_long(PrimitiveType::String, bytes)
        end
      end

      def write_binary(bytes : Bytes) : Nil
        write_long(PrimitiveType::Binary, bytes)
      end

      private def write_long(type : PrimitiveType, bytes : Bytes) : Nil
        header = reserve(5)
        header.value = type.value << 2
        BinaryUtil.write_uint_le_ptr(header + 1, bytes.size.to_u32, 4)
        write(bytes)
      end

      def write_uuid(bytes : Bytes) : Nil
        raise VariantError.new("A UUID takes 16 bytes, got #{bytes.size}") unless bytes.size == 16
        write_header(PrimitiveType::UUID)
        write(bytes)
      end

      # Writes a decimal in the narrowest width that holds `precision` digits and `unscaled`.
      def write_decimal(unscaled : Int128, precision : Int32, scale : Int32) : Nil
        if precision <= 9 && Int32::MIN <= unscaled <= Int32::MAX
          write_scaled(PrimitiveType::Decimal4, scale, unscaled, 4)
        elsif precision <= 18 && Int64::MIN <= unscaled <= Int64::MAX
          write_scaled(PrimitiveType::Decimal8, scale, unscaled, 8)
        else
          write_scaled(PrimitiveType::Decimal16, scale, unscaled, 16)
        end
      end

      private def write_scaled(type : PrimitiveType, scale : Int32, unscaled : Int128, width : Int32) : Nil
        target = reserve(2 + width)
        target.value = type.value << 2
        target[1] = scale.to_u8
        width.times { |i| target[2 + i] = (unscaled >> (8 * i)).to_u8! }
      end

      # Replaces the children written since `start`, which take `sizes` bytes each, by an array of them.
      def wrap_array(start : Int32, sizes : ::Array(Int32), from : Int32) : Nil
        total = @size - start
        count = sizes.size - from
        offset_width = BinaryUtil.byte_width_for(total.to_u32)
        large = count > 0xff
        header = open_gap(start, total, 1_i64 + (large ? 4 : 1) + (count.to_i64 + 1) * offset_width)
        flags = (offset_width - 1).to_u8 | (large ? 0x04_u8 : 0_u8)
        header.value = (flags << 2) | BasicType::Array.value
        cursor = BinaryUtil.write_uint_le_ptr(header + 1, count.to_u32, large ? 4 : 1)
        offset = 0_u32
        cursor = BinaryUtil.write_uint_le_ptr(cursor, offset, offset_width)
        (from...sizes.size).each do |i|
          offset += sizes[i]
          cursor = BinaryUtil.write_uint_le_ptr(cursor, offset, offset_width)
        end
      end

      # Replaces the children written since `start` by an object. `entries[from..]`
      # describes them, ordered by field name.
      def wrap_object(start : Int32, entries : ::Array(Entry), from : Int32) : Nil
        total = @size - start
        count = entries.size - from
        max_id = 0
        in_order = true
        position = start
        (from...entries.size).each do |i|
          entry = entries.unsafe_fetch(i)
          max_id = entry.field_id if entry.field_id > max_id
          in_order = false if entry.start != position
          position += entry.size
        end
        reorder(start, total, entries, from) unless in_order

        id_width = BinaryUtil.byte_width_for(max_id.to_u32)
        offset_width = BinaryUtil.byte_width_for(total.to_u32)
        large = count > 0xff
        header = open_gap(start, total, 1_i64 + (large ? 4 : 1) + count.to_i64 * id_width + (count.to_i64 + 1) * offset_width)
        flags = (offset_width - 1).to_u8 | ((id_width - 1).to_u8 << 2) | (large ? 0x10_u8 : 0_u8)
        header.value = (flags << 2) | BasicType::Object.value
        cursor = BinaryUtil.write_uint_le_ptr(header + 1, count.to_u32, large ? 4 : 1)
        (from...entries.size).each do |i|
          cursor = BinaryUtil.write_uint_le_ptr(cursor, entries.unsafe_fetch(i).field_id.to_u32, id_width)
        end
        offset = 0_u32
        cursor = BinaryUtil.write_uint_le_ptr(cursor, offset, offset_width)
        (from...entries.size).each do |i|
          offset += entries.unsafe_fetch(i).size
          cursor = BinaryUtil.write_uint_le_ptr(cursor, offset, offset_width)
        end
      end

      # Moves the `total` bytes at `start` up by `gap` bytes and returns where the gap begins.
      private def open_gap(start : Int32, total : Int32, gap : Int64) : Pointer(UInt8)
        raise VariantError.new("Variant value exceeds 2 GiB") if gap > Int32::MAX
        reserve(gap.to_i32)
        header = @bytes + start
        (header + gap).move_from(header, total)
        header
      end

      # Puts the children into the order of `entries`.
      private def reorder(start : Int32, total : Int32, entries : ::Array(Entry), from : Int32) : Nil
        copy = reserve(total)
        (from...entries.size).each do |i|
          entry = entries.unsafe_fetch(i)
          copy.copy_from(@bytes + entry.start, entry.size)
          copy += entry.size
        end
        (@bytes + start).copy_from(@bytes + start + total, total)
        @size -= total
      end
    end
  end
end
