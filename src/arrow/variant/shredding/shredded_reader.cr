require "arrow-array"
require "../ref"
require "./schema"
require "./value_buffer"

module Arrow
  module Variant
    # Rebuilds binary Variant values from `value` and `typed_value` columns.
    #
    # :nodoc:
    class ShreddedReader
      # State shared by the nodes of one reader.
      private class Context
        getter buffer = ValueBuffer.new
        # Entries of the objects under construction, innermost last.
        getter entries = [] of ValueBuffer::Entry
        # Element sizes of the arrays under construction, innermost last.
        getter sizes = [] of Int32
        # Counts the metadata dictionaries seen, so that nodes know when the
        # field IDs that they remember are stale.
        getter generation = 0
        getter metadata = VariantMetadata.empty

        @source : Bytes = Bytes.empty
        @added = {} of String => Int32

        def load(bytes : Bytes) : Nil
          @buffer.truncate(0)
          @entries.clear
          @sizes.clear
          return if @generation > 0 && @added.empty? && bytes == @source
          @source = bytes.dup
          @metadata = VariantMetadata.new(@source)
          @added.clear
          @generation += 1
        end

        # Returns the ID of `name`, which the metadata may lack: the writer had to list
        # the shredded fields too, but not every writer does.
        def field_id(name : String) : Int32
          @metadata.find_field_id(name) || begin
            id = @metadata.dictionary_size
            names = @metadata.field_names << name
            @metadata = VariantMetadata.build(names, sorted: false)
            @added[name] = id
            id
          end
        end

        def sort_entries(from : Int32) : Nil
          count = @entries.size - from
          return if count < 2
          tail = Slice.new(@entries.to_unsafe + from, count)
          if @metadata.sorted_strings?
            return if ordered?(tail)
            tail.sort! { |a, b| a.field_id <=> b.field_id }
          else
            tail.sort! do |a, b|
              BinaryUtil.compare_bytes(@metadata.field_name_bytes(a.field_id), @metadata.field_name_bytes(b.field_id))
            end
          end
        end

        private def ordered?(entries : Slice(ValueBuffer::Entry)) : Bool
          (1...entries.size).all? { |i| entries.unsafe_fetch(i - 1).field_id < entries.unsafe_fetch(i).field_id }
        end
      end

      @metadata : BytesColumn
      @root : Node
      @context : Context

      # Reads `storage`, whose `typed_value` follows `schema`. Borrows the arrays.
      def initialize(@storage : StructArray, schema : ShreddingSchema)
        metadata = ShreddedReader.child(@storage, "metadata") || raise VariantError.new("Variant column without metadata")
        @metadata = BytesColumn.new(metadata)
        @context = Context.new
        @root = Node.new(@storage, schema, @context)
      end

      # Returns the value of `row`, or `nil` if it is null. The result refers to
      # memory that the next call overwrites.
      def read(row : Int32) : VariantRef?
        return nil if @storage.null?(row)
        load(row)
        VariantRef.new(@context.metadata, @context.buffer.slice)
      end

      # Yields the metadata and the value bytes of `row`.
      def load(row : Int32) : Nil
        @context.load(@metadata.bytes?(row) || raise VariantError.new("Variant metadata is null at row #{row}"))
        unless @root.write(row)
          # The specification has readers treat a missing value as a Variant null.
          @context.buffer.write_header(PrimitiveType::Null)
        end
      end

      def self.child(group : StructArray, name : String) : ColumnArray?
        group.field_names.index(name).try { |index| group.children[index] }
      end

      # A column that may be dictionary encoded, run-end encoded or constant.
      private struct Leaf
        # The array that holds the values themselves.
        getter base : ColumnArray

        def initialize(@array : ColumnArray)
          base = @array
          while true
            case base
            when DictionaryArray    then base = base.values
            when RunEndEncodedArray then base = base.values
            when ConstantArray      then base = base.value
            else                         break
            end
          end
          @base = base
          @direct = base.same?(@array).as(Bool)
        end

        # Returns where `#base` holds the value of `row`, or `nil` if it is null.
        @[AlwaysInline]
        def locate(row : Int32) : Int32?
          return @array.null?(row) ? nil : row if @direct
          locate_encoded(row)
        end

        private def locate_encoded(row : Int32) : Int32?
          array = @array
          while true
            return nil if array.null?(row)
            case array
            when DictionaryArray
              row = array.key_at(row)
              array = array.values
              unless 0 <= row < array.length
                raise VariantError.new("Dictionary key #{row} is out of range 0...#{array.length}")
              end
            when RunEndEncodedArray
              row = array.physical_index(row)
              array = array.values
            when ConstantArray
              row = 0
              array = array.value
            else
              return row
            end
          end
        end
      end

      # Column of binary values.
      private struct BytesColumn
        def initialize(array : ColumnArray)
          @leaf = Leaf.new(array)
          base = @leaf.base
          unless base.is_a?(BinaryViewArray) || base.is_a?(Utf8ViewArray) || base.data_type.kind.null?
            raise VariantError.new("Variant bytes cannot be read from a #{array.data_type} column")
          end
        end

        # Returns the bytes of `row`, or `nil` if it is null.
        @[AlwaysInline]
        def bytes?(row : Int32) : Bytes?
          return nil unless index = @leaf.locate(row)
          case base = @leaf.base
          when BinaryViewArray, Utf8ViewArray then base.raw_bytes(index)
          end
        end
      end

      # One `value` column and its `typed_value` column.
      private class Node
        @value : BytesColumn?
        @typed : TypedReader?
        @group : StructArray

        def initialize(@group : StructArray, schema : ShreddingSchema, @context : Context)
          @value = ShreddedReader.child(@group, "value").try { |array| BytesColumn.new(array) }
          typed = ShreddedReader.child(@group, "typed_value")
          if typed && schema.type.untyped?
            raise VariantError.new("Variant column has a typed_value that its schema lacks")
          elsif typed.nil? && !schema.type.untyped?
            raise VariantError.new("Variant column has no typed_value for #{schema}")
          end
          @typed = typed ? TypedReader.for(typed, schema, @context) : nil
        end

        # Returns `true` if the group itself is null, which means a missing value.
        def null?(row : Int32) : Bool
          @group.null?(row)
        end

        # Appends the value of `row` to the buffer. Returns `false` if it is missing.
        def write(row : Int32) : Bool
          value = @value.try(&.bytes?(row))
          typed = @typed
          if typed && (index = typed.locate(row))
            if typed.is_a?(ObjectReader)
              typed.write(index, value)
            elsif value
              raise VariantError.new("Invalid variant, conflicting value and typed_value")
            else
              typed.write(index)
            end
            true
          elsif value
            @context.buffer.write(VariantRef.new(@context.metadata, value).value_bytes)
            true
          else
            false
          end
        end
      end

      private abstract class TypedReader
        # Returns the row to pass to `#write` for `row`, or `nil` if it is null.
        abstract def locate(row : Int32) : Int32?
        abstract def write(row : Int32) : Nil

        def self.for(array : ColumnArray, schema : ShreddingSchema, context : Context) : TypedReader
          case schema.type
          when .array?
            case array
            when ListArray          then ArrayReader(ListArray).new(array, schema, context)
            when ListViewArray      then ArrayReader(ListViewArray).new(array, schema, context)
            when FixedSizeListArray then ArrayReader(FixedSizeListArray).new(array, schema, context)
            else                         ShreddedReader.refuse(array, schema)
            end
          when .object?
            ObjectReader.new(ShreddedReader.expect(array, StructArray, schema), schema, context)
          else
            ScalarReader.new(array, schema, context)
          end
        end
      end

      def self.expect(array : ColumnArray, type : T.class, schema : ShreddingSchema) : T forall T
        array.as?(T) || refuse(array, schema)
      end

      def self.refuse(array : ColumnArray, schema : ShreddingSchema) : NoReturn
        raise VariantError.new("A typed_value of #{schema} cannot be read from #{array.data_type}")
      end

      private class ScalarReader < TypedReader
        @leaf : Leaf

        def initialize(array : ColumnArray, @schema : ShreddingSchema, @context : Context)
          @leaf = Leaf.new(array)
          base = @leaf.base
          return if base.data_type.kind.null? || readable?(base)
          raise VariantError.new("A typed_value of #{@schema} cannot be read from #{array.data_type}")
        end

        # Returns `true` if the values of `base` are of the type of the schema. Plain
        # integers and bytes are taken for the dates, times and UUIDs that the schema says they are.
        private def readable?(base : ColumnArray) : Bool
          type = base.data_type
          kind = type.kind
          case @schema.type
          when .boolean?          then base.is_a?(BooleanArray)
          when .int8?             then base.is_a?(Int8Array)
          when .int16?            then base.is_a?(Int16Array)
          when .int32?            then kind.int32?
          when .int64?            then kind.int64?
          when .float32?          then kind.float32? || kind.float16?
          when .float64?          then kind.float64?
          when .date?             then kind.date32? || kind.int32?
          when .time?             then kind.int64? || (kind.time64? && type.time_unit == TimeUnit::Microsecond)
          when .string?, .binary? then kind.utf8_view? || kind.binary_view?
          when .uuid?             then kind.binary_view? || (kind.fixed_size_binary? && type.fixed_byte_width == 16)
          when .decimal?
            (kind.decimal32? || kind.decimal64? || kind.decimal128?) && type.decimal_scale == @schema.scale
          else
            kind.int64? || (kind.timestamp? && type.time_unit == @schema.typed_value_type.try(&.time_unit) &&
              type.timezone.nil? == @schema.typed_value_type.try(&.timezone).nil?)
          end
        end

        @[AlwaysInline]
        def locate(row : Int32) : Int32?
          @leaf.locate(row)
        end

        def write(row : Int32) : Nil
          buffer = @context.buffer
          case base = @leaf.base
          when Int64Array
            value = base.raw_value(row)
            if @schema.type.decimal?
              buffer.write_decimal(value.to_i128, @schema.precision, @schema.scale)
            else
              buffer.write_fixed(int64_type, value)
            end
          when Utf8ViewArray, BinaryViewArray
            bytes = base.raw_bytes(row)
            case @schema.type
            when .string? then buffer.write_string(bytes)
            when .uuid?   then buffer.write_uuid(bytes)
            else               buffer.write_binary(bytes)
            end
          when Float64Array
            buffer.write_fixed(PrimitiveType::Double, base.raw_value(row))
          when BooleanArray
            buffer.write_header(base.raw_value(row) ? PrimitiveType::BooleanTrue : PrimitiveType::BooleanFalse)
          when Int32Array
            value = base.raw_value(row)
            if @schema.type.decimal?
              buffer.write_decimal(value.to_i128, @schema.precision, @schema.scale)
            else
              buffer.write_fixed(@schema.type.date? ? PrimitiveType::Date : PrimitiveType::Int32, value)
            end
          when Decimal128Array
            buffer.write_decimal(base.raw_value(row), @schema.precision, @schema.scale)
          when Float32Array
            buffer.write_fixed(PrimitiveType::Float, base.raw_value(row))
          when FixedSizeBinaryArray
            buffer.write_uuid(base.raw_bytes(row))
          when Float16Array
            buffer.write_fixed(PrimitiveType::Float, base.raw_value(row).to_f32)
          when Int16Array
            buffer.write_fixed(PrimitiveType::Int16, base.raw_value(row))
          when Int8Array
            buffer.write_fixed(PrimitiveType::Int8, base.raw_value(row))
          else
            raise VariantError.new("A typed_value of #{@schema} cannot be read from #{base.data_type}")
          end
        end

        private def int64_type : PrimitiveType
          case @schema.type
          when .time?                then PrimitiveType::Time
          when .timestamp?           then PrimitiveType::Timestamp
          when .timestamp_ntz?       then PrimitiveType::TimestampNTZ
          when .timestamp_nanos?     then PrimitiveType::TimestampNanos
          when .timestamp_ntz_nanos? then PrimitiveType::TimestampNTZNanos
          else                            PrimitiveType::Int64
          end
        end
      end

      # `T` is one of the list arrays.
      private class ArrayReader(T) < TypedReader
        @element : Node

        def initialize(@array : T, schema : ShreddingSchema, @context : Context)
          group = ShreddedReader.expect(@array.values, StructArray, schema)
          @element = Node.new(group, schema.element.not_nil!, @context)
          @available = group.length.as(Int32)
        end

        def locate(row : Int32) : Int32?
          @array.null?(row) ? nil : row
        end

        def write(row : Int32) : Nil
          first, last = @array.value_range(row)
          unless 0 <= first <= last <= @available
            raise VariantError.new("Corrupt shredded array offsets [#{first}, #{last})")
          end
          buffer = @context.buffer
          sizes = @context.sizes
          start = buffer.size
          from = sizes.size
          (first...last).each do |index|
            position = buffer.size
            missing = @element.null?(index) || !@element.write(index)
            buffer.write_header(PrimitiveType::Null) if missing
            sizes << buffer.size - position
          end
          buffer.wrap_array(start, sizes, from)
          sizes.truncate(0, from)
        end
      end

      private class ObjectReader < TypedReader
        private UNKNOWN = -2
        private NONE    = -1

        @names : Array(String)
        @fields : Array(Node)
        @index = {} of Bytes => Int32
        # Field ID of each shredded field in the current metadata.
        @ids : Array(Int32)
        # Which shredded field each field ID stands for in the current metadata.
        @field_of = [] of Int32
        @generation = 0

        def initialize(@array : StructArray, schema : ShreddingSchema, @context : Context)
          @names = schema.fields.keys
          @names.each_with_index { |name, i| @index[name.to_slice] = i }
          @ids = Array(Int32).new(@names.size, UNKNOWN)
          @fields = Array(Node).new(@names.size)
          schema.fields.each do |name, field|
            group = ShreddedReader.child(@array, name) || raise VariantError.new("Shredded field #{name.inspect} has no column")
            @fields << Node.new(ShreddedReader.expect(group, StructArray, field), field, @context)
          end
        end

        def locate(row : Int32) : Int32?
          @array.null?(row) ? nil : row
        end

        def write(row : Int32) : Nil
          write(row, nil)
        end

        # Writes the shredded fields of `row` together with the other fields, which `value` holds.
        def write(row : Int32, value : Bytes?) : Nil
          if @generation != @context.generation
            @generation = @context.generation
            @field_of.clear
            @ids.fill(UNKNOWN)
          end
          buffer = @context.buffer
          entries = @context.entries
          start = buffer.size
          from = entries.size

          @fields.each_with_index do |field, index|
            position = buffer.size
            next if field.null?(row) || !field.write(row)
            id = @ids.unsafe_fetch(index)
            id = @ids[index] = @context.field_id(@names[index]) if id == UNKNOWN
            entries << ValueBuffer::Entry.new(id, position, buffer.size - position)
          end
          write_unshredded(value) if value

          @context.sort_entries(from)
          buffer.wrap_object(start, entries, from)
          entries.truncate(0, from)
        end

        # A field must not be in both places. If it is, the shredded one counts, even
        # when it is missing.
        private def write_unshredded(value : Bytes) : Nil
          ref = VariantRef.new(@context.metadata, value)
          unless ref.basic_type.object?
            raise VariantError.new("Invalid variant, non-object value with shredded fields")
          end
          buffer = @context.buffer
          budget = value.size
          ref.each_field_id do |id, child|
            index = id < @field_of.size ? @field_of.unsafe_fetch(id) : UNKNOWN
            index = resolve(ref.metadata, id) if index == UNKNOWN
            next unless index == NONE
            bytes = child.value_bytes
            budget -= bytes.size
            raise VariantError.new("Corrupt Variant with overlapping values") if budget < 0
            @context.entries << ValueBuffer::Entry.new(id, buffer.size, bytes.size)
            buffer.write(bytes)
          end
        end

        private def resolve(metadata : VariantMetadata, id : Int32) : Int32
          index = @index[metadata.field_name_bytes(id)]? || NONE
          while @field_of.size <= id
            @field_of << UNKNOWN
          end
          @field_of[id] = index
        end
      end
    end
  end
end
