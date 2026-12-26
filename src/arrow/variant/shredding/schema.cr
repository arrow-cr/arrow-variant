require "arrow-array"
require "../metadata"
require "../encoder"

module Arrow
  module Variant
    # The type of a `typed_value` column in a shredded Variant.
    enum ShreddedType : UInt8
      # Nothing is shredded: the values stay in the binary `value` column.
      Untyped
      Boolean
      Int8
      Int16
      Int32
      Int64
      Float32
      Float64
      Decimal
      Date
      Time
      Timestamp
      TimestampNTZ
      TimestampNanos
      TimestampNTZNanos
      Binary
      String
      UUID
      Array
      Object

      # Returns `true` for every type except `Untyped`, `Array` and `Object`.
      def scalar? : Bool
        !(untyped? || array? || object?)
      end
    end

    # Which parts of a Variant column are stored in typed columns, following the
    # Parquet Variant Shredding specification.
    #
    # ```
    # alias Schema = Arrow::Variant::ShreddingSchema
    # schema = Schema.object({
    #   "id"   => Schema.int64,
    #   "tags" => Schema.array(Schema.string),
    # })
    # puts schema # => OBJECT<id: INT64, tags: ARRAY<STRING>>
    # ```
    class ShreddingSchema
      # Deepest nesting accepted, so that a schema read from a file cannot overflow the stack.
      MAX_DEPTH = 500

      # Marks the `typed_value` field of a UUID column, whose type is `FixedSizeBinary(16)`.
      UUID_METADATA = {"ARROW:extension:name" => "arrow.uuid", "ARROW:extension:metadata" => ""}

      # Type of the `typed_value` column.
      getter type : ShreddedType
      # Precision of a `Decimal`, from 1 to 38.
      getter precision : Int32
      # Scale of a `Decimal`, from 0 to its precision.
      getter scale : Int32
      # The shredded fields of an `Object`.
      getter fields : Hash(::String, ShreddingSchema)
      # The schema of the elements of an `Array`.
      getter element : ShreddingSchema?
      # Number of nested levels below this one.
      getter depth : Int32

      protected def initialize(
        @type : ShreddedType,
        @precision : Int32 = 0,
        @scale : Int32 = 0,
        @fields : Hash(::String, ShreddingSchema) = {} of ::String => ShreddingSchema,
        @element : ShreddingSchema? = nil,
      )
        deepest = @element.try(&.depth) || -1
        @fields.each_value { |field| deepest = Math.max(deepest, field.depth) }
        @depth = deepest + 1
        raise VariantError.new("Shredding schema is nested deeper than #{MAX_DEPTH} levels") if @depth > MAX_DEPTH
      end

      {% for name in %w(untyped boolean int8 int16 int32 int64 float32 float64 date time timestamp binary string uuid) %}
        # Returns the {{ name.upcase.id }} schema.
        def self.{{ name.id }} : ShreddingSchema
          new(ShreddedType.parse({{ name }}))
        end
      {% end %}

      # Returns the schema of timestamps without a time zone, in microseconds.
      def self.timestamp_ntz : ShreddingSchema
        new(ShreddedType::TimestampNTZ)
      end

      # Returns the schema of UTC timestamps in nanoseconds.
      def self.timestamp_nanos : ShreddingSchema
        new(ShreddedType::TimestampNanos)
      end

      # Returns the schema of timestamps without a time zone, in nanoseconds.
      def self.timestamp_ntz_nanos : ShreddingSchema
        new(ShreddedType::TimestampNTZNanos)
      end

      # Returns the schema of a scalar `type` other than `Decimal`.
      def self.scalar(type : ShreddedType) : ShreddingSchema
        raise VariantError.new("#{type} needs more than a type") unless type.untyped? || (type.scalar? && !type.decimal?)
        new(type)
      end

      # Returns the schema of decimals with up to `precision` digits, `scale` of them after the point.
      def self.decimal(precision : Int, scale : Int) : ShreddingSchema
        unless 1 <= precision <= 38 && 0 <= scale <= precision
          raise VariantError.new("Invalid shredded decimal precision #{precision} and scale #{scale}")
        end
        new(ShreddedType::Decimal, precision: precision.to_i32, scale: scale.to_i32)
      end

      # Returns the schema of arrays whose elements follow `element`.
      def self.array(element : ShreddingSchema) : ShreddingSchema
        new(ShreddedType::Array, element: element)
      end

      # Returns the schema of objects whose named fields are shredded. The other
      # fields of an object stay in its binary `value` column.
      def self.object(fields : Hash(::String, ShreddingSchema)) : ShreddingSchema
        raise VariantError.new("A shredded object needs at least one field") if fields.empty?
        new(ShreddedType::Object, fields: fields.dup)
      end

      # Returns the schema equivalent to the dotted paths of a `VariantShredder` layout.
      #
      # ```
      # specs = [Arrow::Variant::ShreddedFieldSpec.new("user.id", Arrow::DataType.int64)]
      # puts Arrow::Variant::ShreddingSchema.from_specs(specs) # => OBJECT<user: OBJECT<id: INT64>>
      # ```
      def self.from_specs(specs : Enumerable(ShreddedFieldSpec)) : ShreddingSchema
        entries = specs.map { |spec| {spec.segments, from_data_type(spec.data_type)} }
        entries.empty? ? untyped : from_paths(entries.to_a, 0)
      end

      private def self.from_paths(entries : ::Array({::Array(::String), ShreddingSchema}), level : Int32) : ShreddingSchema
        fields = {} of ::String => ShreddingSchema
        entries.group_by { |(segments, _)| segments[level] }.each do |name, group|
          leaf = group.find { |(segments, _)| segments.size == level + 1 }
          if leaf && group.size > 1
            raise VariantError.new("Shredded path #{leaf[0].join('.').inspect} is both a value and an object")
          end
          fields[name] = leaf ? leaf[1] : from_paths(group, level + 1)
        end
        object(fields)
      end

      # Returns the schema that stores values as `data_type`: structs become
      # objects and lists become arrays, and 16-byte `FixedSizeBinary` becomes UUIDs.
      #
      # Types that Variant lacks count as the closest one that loses nothing: `Float16`
      # as `float32`, `Date64` as `date`, times of any unit as `time`, and binary of any
      # other fixed size as `binary`.
      #
      # ```
      # type = Arrow::DataType.struct_type([{"id", Arrow::DataType.int64}])
      # puts Arrow::Variant::ShreddingSchema.from_data_type(type) # => OBJECT<id: INT64>
      # ```
      def self.from_data_type(data_type : DataType) : ShreddingSchema
        from_type(data_type, 0, grouped: false)
      end

      # Returns the schema of a stored Variant struct, whose fields are
      # `metadata`, `value` and `typed_value`. Raises `VariantError` if a `typed_value` has
      # a type that the specification does not allow.
      def self.from_storage(data_type : DataType) : ShreddingSchema
        from_group(data_type, 0)
      end

      private def self.from_group(data_type : DataType, depth : Int32) : ShreddingSchema
        unless data_type.kind.struct?
          raise VariantError.new("A shredded Variant group must be a struct, got #{data_type}")
        end
        check_depth(depth)
        names = data_type.child_names || [] of ::String
        index = names.index("typed_value")
        return untyped unless index
        from_type(data_type.child_types.not_nil![index], depth, grouped: true)
      end

      # `grouped` tells whether nested types are structs of `value` and `typed_value`.
      private def self.from_child(data_type : DataType, depth : Int32, grouped : Bool) : ShreddingSchema
        grouped ? from_group(data_type, depth) : from_type(data_type, depth, grouped)
      end

      private def self.check_depth(depth : Int32) : Nil
        raise VariantError.new("Shredding schema is nested deeper than #{MAX_DEPTH} levels") if depth > MAX_DEPTH
      end

      private def self.from_type(data_type : DataType, depth : Int32, grouped : Bool) : ShreddingSchema
        check_depth(depth)
        case data_type.kind
        when .boolean?     then boolean
        when .int8?        then int8
        when .int16?       then int16
        when .int32?       then int32
        when .int64?       then int64
        when .float32?     then float32
        when .float64?     then float64
        when .date32?      then date
        when .utf8_view?   then string
        when .binary_view? then binary
        when .timestamp?   then from_timestamp(data_type)
        when .decimal32?, .decimal64?, .decimal128?
          decimal(data_type.decimal_precision, data_type.decimal_scale)
        when .dictionary?
          from_type(data_type.dict_value_type, depth + 1, grouped)
        when .run_end_encoded?
          from_type(data_type.run_value_type, depth + 1, grouped)
        when .list?, .list_view?, .fixed_size_list?
          array(from_child(data_type.child_field.data_type, depth + 1, grouped))
        when .struct?
          fields = {} of ::String => ShreddingSchema
          names = data_type.child_names || [] of ::String
          types = data_type.child_types || [] of DataType
          names.each_with_index do |name, index|
            raise VariantError.new("Duplicate shredded field #{name.inspect}") if fields.has_key?(name)
            fields[name] = from_child(types[index], depth + 1, grouped)
          end
          object(fields)
        else
          exact = from_fixed_width(data_type) || (grouped ? nil : from_similar(data_type))
          exact || raise VariantError.new("Unsupported shredded value type: #{data_type}")
        end
      end

      # Returns the schema of the types whose parameters decide whether Variant has them.
      private def self.from_fixed_width(data_type : DataType) : ShreddingSchema?
        case data_type.kind
        when .time64?            then data_type.time_unit == TimeUnit::Microsecond ? time : nil
        when .fixed_size_binary? then data_type.fixed_byte_width == 16 ? uuid : nil
        end
      end

      # Returns the schema that holds every value of `data_type`, which Variant lacks.
      private def self.from_similar(data_type : DataType) : ShreddingSchema?
        case data_type.kind
        when .float16?           then float32
        when .date64?            then date
        when .time32?, .time64?  then time
        when .fixed_size_binary? then binary
        when .decimal256?
          data_type.decimal_precision <= 38 ? decimal(data_type.decimal_precision, data_type.decimal_scale) : nil
        end
      end

      private def self.from_timestamp(data_type : DataType) : ShreddingSchema
        utc = !data_type.timezone.nil?
        case data_type.time_unit
        when TimeUnit::Microsecond then utc ? timestamp : timestamp_ntz
        when TimeUnit::Nanosecond  then utc ? timestamp_nanos : timestamp_ntz_nanos
        else                            raise VariantError.new("Unsupported shredded value type: #{data_type}")
        end
      end

      # Returns the type of the struct that stores a Variant column with this schema.
      def storage_type : DataType
        DataType.struct_type([Field.new("metadata", DataType.binary_view, nullable: false)] + value_fields)
      end

      # Returns the type of the struct that stores a shredded field or array element.
      protected def group_type : DataType
        DataType.struct_type(value_fields)
      end

      private def value_fields : ::Array(Field)
        fields = [Field.new("value", DataType.binary_view)]
        if typed = typed_value_type
          fields << Field.new("typed_value", typed, metadata: @type.uuid? ? UUID_METADATA : nil)
        end
        fields
      end

      # Returns the type of the `typed_value` column, or `nil` if nothing is shredded.
      #
      # Object fields and array elements are required groups, as the specification
      # demands: a missing field has neither a `value` nor a `typed_value`.
      def typed_value_type : DataType?
        case @type
        in .untyped?             then nil
        in .boolean?             then DataType.boolean
        in .int8?                then DataType.int8
        in .int16?               then DataType.int16
        in .int32?               then DataType.int32
        in .int64?               then DataType.int64
        in .float32?             then DataType.float32
        in .float64?             then DataType.float64
        in .decimal?             then DataType.decimal128(@precision, @scale)
        in .date?                then DataType.date32
        in .time?                then DataType.time64(TimeUnit::Microsecond)
        in .timestamp?           then DataType.timestamp(TimeUnit::Microsecond, "UTC")
        in .timestamp_ntz?       then DataType.timestamp(TimeUnit::Microsecond)
        in .timestamp_nanos?     then DataType.timestamp(TimeUnit::Nanosecond, "UTC")
        in .timestamp_ntz_nanos? then DataType.timestamp(TimeUnit::Nanosecond)
        in .binary?              then DataType.binary_view
        in .uuid?                then DataType.fixed_size_binary(16)
        in .string?              then DataType.utf8_view
        in .array?               then DataType.list(Field.new("element", @element.not_nil!.group_type, nullable: false))
        in .object?              then DataType.struct_type(@fields.map { |name, field| Field.new(name, field.group_type, nullable: false) })
        end
      end

      # Two schemas are equal if they shred the same values into the same types,
      # whatever the order of the fields.
      def ==(other : ShreddingSchema) : Bool
        @type == other.type && @precision == other.precision && @scale == other.scale &&
          @fields == other.fields && @element == other.element
      end

      def_hash @type, @precision, @scale, @fields, @element

      def to_s(io : IO) : Nil
        case @type
        when .array?
          io << "ARRAY<" << @element << '>'
        when .object?
          io << "OBJECT<"
          @fields.join(io, ", ") { |(name, field), out_io| out_io << name << ": " << field }
          io << '>'
        when .decimal?
          io << "DECIMAL(" << @precision << ", " << @scale << ')'
        else
          @type.to_s.upcase(io)
        end
      end

      def inspect(io : IO) : Nil
        to_s(io)
      end
    end
  end
end
