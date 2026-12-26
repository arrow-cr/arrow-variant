require "arrow-array"
require "../ref"
require "./schema"
require "./value_buffer"

module Arrow
  module Variant
    # Splits Variant values into the `value` and `typed_value` columns of a
    # `ShreddingSchema`.
    #
    # :nodoc:
    class ShreddedBuilder
      # State shared by the nodes of one builder.
      private class Context
        getter pool : MemoryPool
        getter? exact_types : Bool
        # Scratch space for the unshredded fields of an object.
        getter buffer = ValueBuffer.new
        # Counts the distinct metadata dictionaries seen, so that nodes know when
        # the field IDs that they remember are stale.
        getter generation = 0
        # Bytes that the current value can still account for.
        property budget = 0_i64

        @metadata : Bytes = Bytes.empty

        def initialize(@pool : MemoryPool, @exact_types : Bool)
        end

        def metadata=(bytes : Bytes) : Nil
          return if @generation > 0 && bytes == @metadata
          @metadata = bytes
          @generation += 1
        end

        # Values that share bytes would let a small Variant expand without limit.
        def spend(bytes : Int32) : Nil
          @budget -= bytes
          raise VariantError.new("Corrupt Variant with overlapping values") if @budget < 0
        end
      end

      @metadata : BinaryViewArrayBuilder
      @validity : ValidityBitmapBuilder
      @root : Node
      @context : Context
      getter length = 0

      def initialize(@schema : ShreddingSchema, capacity : Int32, pool : MemoryPool, exact_types : Bool)
        @context = Context.new(pool, exact_types)
        @root = root = Node.new(@schema, @context, capacity)
        @metadata = metadata = ShreddedBuilder.owning(root) { BinaryViewArrayBuilder.new(capacity, pool: pool) }
        @validity = ShreddedBuilder.owning(root, metadata) { ValidityBitmapBuilder.new(capacity, pool: pool) }
      end

      # Returns the result of the block, or frees `parts` if it raises.
      def self.owning(*parts, &)
        yield
      rescue ex
        parts.each(&.release)
        raise ex
      end

      def append(ref : VariantRef) : Nil
        @context.metadata = ref.metadata.bytes
        @context.budget = (ref.end_offset - ref.offset).to_i64
        @metadata.append(ref.metadata.bytes)
        @root.append(ref)
        @validity.append(true)
        @length += 1
      end

      def append_null : Nil
        @metadata.append(VariantMetadata::EMPTY_BYTES)
        @root.append_missing
        @validity.append(false)
        @length += 1
      end

      def finish : StructArray
        children = [@metadata.finish] of ColumnArray
        validity : ValidityBitmap? = nil
        begin
          @root.finish(children)
          validity = @validity.finish
          names = children.size == 3 ? ["metadata", "value", "typed_value"] : ["metadata", "value"]
          StructArray.new(names, children, @length, validity, @schema.storage_type)
        rescue ex
          validity.try(&.release)
          children.each(&.release)
          raise ex
        end
      end

      def release : Nil
        @metadata.release
        @validity.release
        @root.release
      end

      # Writes one `value` column and its `typed_value` column.
      private class Node
        @value : BinaryViewArrayBuilder
        @typed : TypedBuilder?

        def initialize(schema : ShreddingSchema, @context : Context, capacity : Int32)
          @value = value = BinaryViewArrayBuilder.new(capacity, pool: @context.pool)
          @typed = ShreddedBuilder.owning(value) { TypedBuilder.for(schema, @context, capacity) }
        end

        def append(ref : VariantRef) : Nil
          typed = @typed
          return append_value(ref) unless typed
          case typed
          when ObjectBuilder
            if ref.basic_type.object?
              typed.append(ref, @value)
            else
              append_value(ref)
              typed.append_null
            end
          else
            if typed.append?(ref)
              @value.append_null
            else
              append_value(ref)
              typed.append_null
            end
          end
        end

        private def append_value(ref : VariantRef) : Nil
          bytes = ref.value_bytes
          @context.spend(bytes.size)
          @value.append(bytes)
        end

        def append_missing : Nil
          @value.append_null
          @typed.try(&.append_null)
        end

        def finish(children : Array(ColumnArray)) : Nil
          children << @value.finish
          if typed = @typed
            children << typed.finish
          end
        end

        # Returns the finished columns as the group of a field or an array element.
        def finish_group(length : Int32, data_type : DataType) : StructArray
          children = [] of ColumnArray
          begin
            finish(children)
            names = children.size == 2 ? ["value", "typed_value"] : ["value"]
            StructArray.new(names, children, length, nil, data_type)
          rescue ex
            children.each(&.release)
            raise ex
          end
        end

        def release : Nil
          @value.release
          @typed.try(&.release)
        end
      end

      private abstract class TypedBuilder
        # Appends `ref` if this column can hold it, and returns whether it did.
        abstract def append?(ref : VariantRef) : Bool
        abstract def append_null : Nil
        abstract def finish : ColumnArray
        abstract def release : Nil

        def self.for(schema : ShreddingSchema, context : Context, capacity : Int32) : TypedBuilder?
          pool = context.pool
          type = schema.typed_value_type
          return nil unless type
          case schema.type
          when .untyped?
            nil
          when .array?
            ArrayBuilder.new(schema, context, capacity)
          when .object?
            ObjectBuilder.new(schema, context, capacity)
          when .decimal?
            DecimalBuilder.new(schema, context, capacity)
          when .boolean?
            BooleanBuilder.new(BooleanArrayBuilder.new(capacity, pool: pool))
          when .string?
            StringBuilder.new(context, Utf8ViewArrayBuilder.new(capacity, pool: pool))
          when .binary?
            BinaryBuilder.new(context, BinaryViewArrayBuilder.new(capacity, pool: pool))
          when .uuid?
            UUIDBuilder.new(FixedSizeBinaryArrayBuilder.new(16, capacity, pool))
          when .int8?
            IntBuilder(Int8).new(context, capacity)
          when .int16?
            IntBuilder(Int16).new(context, capacity)
          when .int32?
            IntBuilder(Int32).new(context, capacity)
          when .int64?
            IntBuilder(Int64).new(context, capacity)
          when .float32?
            FixedBuilder(Float32).new(type, PrimitiveType::Float, capacity, pool)
          when .float64?
            FixedBuilder(Float64).new(type, PrimitiveType::Double, capacity, pool)
          when .date?
            FixedBuilder(Int32).new(type, PrimitiveType::Date, capacity, pool)
          when .time?
            FixedBuilder(Int64).new(type, PrimitiveType::Time, capacity, pool)
          when .timestamp?
            FixedBuilder(Int64).new(type, PrimitiveType::Timestamp, capacity, pool)
          when .timestamp_ntz?
            FixedBuilder(Int64).new(type, PrimitiveType::TimestampNTZ, capacity, pool)
          when .timestamp_nanos?
            FixedBuilder(Int64).new(type, PrimitiveType::TimestampNanos, capacity, pool)
          else
            FixedBuilder(Int64).new(type, PrimitiveType::TimestampNTZNanos, capacity, pool)
          end
        end
      end

      # Column of one primitive type whose bytes are copied unchanged.
      private class FixedBuilder(T) < TypedBuilder
        @builder : PrimitiveArrayBuilder(T)

        def initialize(type : DataType, @primitive : PrimitiveType, capacity : Int32, pool : MemoryPool)
          @builder = PrimitiveArrayBuilder(T).new(capacity, pool: pool, data_type: type)
        end

        def append?(ref : VariantRef) : Bool
          return false unless ref.header_byte == @primitive.value << 2
          bytes = ref.value_bytes
          @builder.append(IO::ByteFormat::LittleEndian.decode(T, bytes + 1))
          true
        end

        def append_null : Nil
          @builder.append_null
        end

        def finish : ColumnArray
          @builder.finish
        end

        def release : Nil
          @builder.release
        end
      end

      # Column of integers. The integer and decimal types of Variant are
      # interchangeable, so any whole number in range is accepted.
      private class IntBuilder(T) < TypedBuilder
        @builder : PrimitiveArrayBuilder(T)

        def initialize(@context : Context, capacity : Int32)
          @builder = PrimitiveArrayBuilder(T).new(capacity, pool: @context.pool)
        end

        def append?(ref : VariantRef) : Bool
          number = ref.as_i64
          if @context.exact_types?
            return false unless number && ref.value_bytes.size == sizeof(T) + 1
          elsif number.nil?
            return false unless decimal = ref.as_decimal
            unscaled = ShreddedBuilder.rescale(decimal, 0)
            return false unless unscaled && Int64::MIN <= unscaled <= Int64::MAX
            number = unscaled.to_i64
          end
          return false unless T::MIN <= number <= T::MAX
          @builder.append(T.new!(number))
          true
        end

        def append_null : Nil
          @builder.append_null
        end

        def finish : ColumnArray
          @builder.finish
        end

        def release : Nil
          @builder.release
        end
      end

      private class DecimalBuilder < TypedBuilder
        @builder : Decimal128ArrayBuilder
        @limit : Int128
        @width : Int32

        def initialize(schema : ShreddingSchema, @context : Context, capacity : Int32)
          @scale = schema.scale.as(Int32)
          @limit = 10_i128 ** schema.precision
          @width = schema.precision <= 9 ? 4 : (schema.precision <= 18 ? 8 : 16)
          @builder = Decimal128ArrayBuilder.new(schema.precision, @scale, capacity, @context.pool)
        end

        def append?(ref : VariantRef) : Bool
          decimal = ref.as_decimal
          if @context.exact_types?
            return false unless decimal && decimal.scale == @scale && ref.value_bytes.size == @width + 2
          elsif decimal.nil?
            return false unless number = ref.as_i64
            decimal = VariantDecimal.new(number.to_i128, 0_u8)
          end
          unscaled = ShreddedBuilder.rescale(decimal, @scale)
          return false unless unscaled && -@limit < unscaled < @limit
          @builder.append(unscaled)
          true
        end

        def append_null : Nil
          @builder.append_null
        end

        def finish : ColumnArray
          @builder.finish
        end

        def release : Nil
          @builder.release
        end
      end

      # Returns the unscaled value of `decimal` at `scale`, or `nil` if that is not exact.
      def self.rescale(decimal : VariantDecimal, scale : Int32) : Int128?
        shift = scale - decimal.scale.to_i32
        return decimal.unscaled if shift == 0 || decimal.unscaled == 0
        if shift > 0
          factor = 10_i128 ** shift
          return nil unless Int128::MIN // factor < decimal.unscaled < Int128::MAX // factor
          decimal.unscaled * factor
        else
          factor = 10_i128 ** -shift
          decimal.unscaled.remainder(factor) == 0 ? decimal.unscaled.tdiv(factor) : nil
        end
      end

      private class BooleanBuilder < TypedBuilder
        def initialize(@builder : BooleanArrayBuilder)
        end

        def append?(ref : VariantRef) : Bool
          value = ref.as_bool
          return false if value.nil?
          @builder.append(value)
          true
        end

        def append_null : Nil
          @builder.append_null
        end

        def finish : ColumnArray
          @builder.finish
        end

        def release : Nil
          @builder.release
        end
      end

      private class StringBuilder < TypedBuilder
        def initialize(@context : Context, @builder : Utf8ViewArrayBuilder)
        end

        def append?(ref : VariantRef) : Bool
          # Text that is not UTF-8 has no place in an Arrow string column.
          return false unless (bytes = ref.as_str_bytes) && Unicode.valid?(bytes)
          @context.spend(bytes.size)
          @builder.append_bytes(bytes)
          true
        end

        def append_null : Nil
          @builder.append_null
        end

        def finish : ColumnArray
          @builder.finish
        end

        def release : Nil
          @builder.release
        end
      end

      private class BinaryBuilder < TypedBuilder
        def initialize(@context : Context, @builder : BinaryViewArrayBuilder)
        end

        def append?(ref : VariantRef) : Bool
          return false unless bytes = ref.as_bytes
          @context.spend(bytes.size)
          @builder.append(bytes)
          true
        end

        def append_null : Nil
          @builder.append_null
        end

        def finish : ColumnArray
          @builder.finish
        end

        def release : Nil
          @builder.release
        end
      end

      private class UUIDBuilder < TypedBuilder
        def initialize(@builder : FixedSizeBinaryArrayBuilder)
        end

        def append?(ref : VariantRef) : Bool
          return false unless ref.header_byte == PrimitiveType::UUID.value << 2
          @builder.append(ref.value_bytes + 1)
          true
        end

        def append_null : Nil
          @builder.append_null
        end

        def finish : ColumnArray
          @builder.finish
        end

        def release : Nil
          @builder.release
        end
      end

      private class ArrayBuilder < TypedBuilder
        @offsets : ListArrayBuilder
        @element : Node
        @type : DataType
        @element_type : DataType

        def initialize(schema : ShreddingSchema, @context : Context, capacity : Int32)
          element = schema.element.not_nil!
          @type = schema.typed_value_type.not_nil!
          @element_type = @type.child_types.not_nil!.first
          @offsets = offsets = ListArrayBuilder.new(capacity, @context.pool)
          @element = ShreddedBuilder.owning(offsets) { Node.new(element, @context, capacity) }
        end

        def append?(ref : VariantRef) : Bool
          return false unless ref.basic_type.array?
          @offsets.append_list(ref.size)
          ref.each_element do |element|
            @context.spend(1)
            @element.append(element)
          end
          true
        end

        def append_null : Nil
          @offsets.append_null
        end

        def finish : ColumnArray
          values = @element.finish_group(@offsets.current_offset, @element_type)
          begin
            @offsets.finish(values, @type)
          rescue ex
            values.release
            raise ex
          end
        end

        def release : Nil
          @offsets.release
          @element.release
        end
      end

      private class ObjectBuilder < TypedBuilder
        private UNKNOWN = -2
        private NONE    = -1

        @names : Array(String)
        @types : Array(DataType)
        @type : DataType
        @fields = [] of Node
        @validity : ValidityBitmapBuilder
        @length = 0
        # Which shredded field each field ID stands for in the current metadata.
        @field_of = [] of Int32
        @generation = 0
        # Number of the object in which each shredded field was last present.
        @seen : Array(Int64)
        @serial = 0_i64
        @entries = [] of ValueBuffer::Entry

        def initialize(schema : ShreddingSchema, @context : Context, capacity : Int32)
          @type = schema.typed_value_type.not_nil!
          @names = schema.fields.keys
          @index = {} of Bytes => Int32
          @names.each_with_index { |name, i| @index[name.to_slice] = i }
          @types = @type.child_types.not_nil!
          @seen = Array(Int64).new(@names.size, 0_i64)
          @validity = ValidityBitmapBuilder.new(capacity, pool: @context.pool)
          begin
            schema.fields.each_value { |field| @fields << Node.new(field, @context, capacity) }
          rescue ex
            @fields.each(&.release)
            @validity.release
            raise ex
          end
        end

        def append?(ref : VariantRef) : Bool
          raise VariantError.new("An object is appended together with its value column")
        end

        # Appends the shredded fields of `ref` and leaves the others to `value`.
        def append(ref : VariantRef, value : BinaryViewArrayBuilder) : Nil
          serial = @serial += 1
          buffer = @context.buffer
          start = buffer.size
          metadata = ref.metadata
          if @generation != @context.generation
            @generation = @context.generation
            @field_of.clear
          end
          # Nested objects use their own node, so nothing else touches these entries.
          @entries.clear
          ref.each_field_id do |id, child|
            index = id < @field_of.size ? @field_of.unsafe_fetch(id) : UNKNOWN
            index = resolve(metadata, id) if index == UNKNOWN
            if index == NONE
              bytes = child.value_bytes
              @context.spend(bytes.size)
              @entries << ValueBuffer::Entry.new(id, buffer.size, bytes.size)
              buffer.write(bytes)
            else
              if @seen.unsafe_fetch(index) == serial
                raise VariantError.new("Corrupt Variant object with duplicate field #{@names[index].inspect}")
              end
              @seen[index] = serial
              @context.spend(1)
              @fields.unsafe_fetch(index).append(child)
            end
          end
          @fields.each_with_index do |field, index|
            field.append_missing unless @seen.unsafe_fetch(index) == serial
          end

          if @entries.empty?
            value.append_null
          else
            buffer.wrap_object(start, @entries, 0)
            value.append(buffer.slice(start))
            buffer.truncate(start)
          end
          @validity.append(true)
          @length += 1
        end

        private def resolve(metadata : VariantMetadata, id : Int32) : Int32
          index = @index[metadata.field_name_bytes(id)]? || NONE
          while @field_of.size <= id
            @field_of << UNKNOWN
          end
          @field_of[id] = index
        end

        def append_null : Nil
          @fields.each(&.append_missing)
          @validity.append(false)
          @length += 1
        end

        def finish : ColumnArray
          children = [] of ColumnArray
          validity : ValidityBitmap? = nil
          begin
            @fields.each_with_index { |field, i| children << field.finish_group(@length, @types[i]) }
            validity = @validity.finish
            StructArray.new(@names, children, @length, validity, @type)
          rescue ex
            validity.try(&.release)
            children.each(&.release)
            raise ex
          end
        end

        def release : Nil
          @validity.release
          @fields.each(&.release)
        end
      end
    end
  end
end
