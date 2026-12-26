require "../ref"
require "./schema"

module Arrow
  module Variant
    # Chooses the `ShreddingSchema` that suits a sample of Variant values.
    #
    # Mixed types are fine: the most common one is shredded, and the values of
    # other types stay in the `value` column.
    #
    # :nodoc:
    class SchemaInference
      # What was seen at one place of the documents.
      private class Shape
        getter total = 0
        getter objects = 0
        getter arrays = 0
        getter elements = 0
        getter fields = {} of String => Shape
        getter element : Shape?

        @integers = 0
        @decimals = 0
        # Most digits before and after the decimal point.
        @whole = 1
        @scale = 0
        @scalars = {} of ShreddedType => Int32

        def add(ref : VariantRef, depth : Int32) : Nil
          @total += 1
          case type = ref.type
          when .null?
            @total -= 1
          when .object?
            @objects += 1
            return if depth <= 0
            ref.each_field { |name, child| (@fields[name] ||= Shape.new).add(child, depth - 1) }
          when .array?
            @arrays += 1
            @elements += ref.size
            return if depth <= 0
            element = @element ||= Shape.new
            ref.each_element { |child| element.add(child, depth - 1) }
          when .int8?, .int16?, .int32?, .int64?
            @integers += 1
            ref.as_i64.try { |number| add_digits(number.to_i128, 0) }
          when .decimal?
            @decimals += 1
            ref.as_decimal.try { |number| add_digits(number.unscaled, number.scale.to_i32) }
          else
            type = ShreddedType.parse(type.to_s)
            @scalars[type] = @scalars.fetch(type, 0) + 1
          end
        end

        private def add_digits(unscaled : Int128, scale : Int32) : Nil
          digits = 0
          while unscaled != 0
            unscaled = unscaled.tdiv(10)
            digits += 1
          end
          @whole = Math.max(@whole, digits - scale)
          @scale = Math.max(@scale, scale)
        end

        # Returns the schema for values that should be present in `parents` places.
        # `budget` is how many more columns may be made.
        def schema(parents : Int32, min_presence : Float64, budget : Pointer(Int32)) : ShreddingSchema?
          needed = Math.max(1.0, parents * min_presence)
          numbers = @integers + @decimals
          best, count = @scalars.max_by? { |(_, seen)| seen } || {ShreddedType::Untyped, 0}
          most = {numbers, @objects, @arrays, count}.max
          return nil if most == 0 || most < needed || budget.value <= 0

          if @objects == most
            object_schema(min_presence, budget)
          elsif @arrays == most
            element = @element.try(&.schema(@elements, min_presence, budget))
            element ? ShreddingSchema.array(element) : nil
          elsif numbers == most
            budget.value -= 1
            number_schema
          else
            budget.value -= 1
            ShreddingSchema.scalar(best)
          end
        end

        private def object_schema(min_presence : Float64, budget : Pointer(Int32)) : ShreddingSchema?
          chosen = {} of String => ShreddingSchema
          common = @fields.to_a.sort_by! { |(name, shape)| {-shape.total, name} }
          common.each do |(name, shape)|
            if schema = shape.schema(@objects, min_presence, budget)
              chosen[name] = schema
            end
          end
          return nil if chosen.empty?
          ShreddingSchema.object(chosen.to_a.sort_by!(&.first).to_h)
        end

        private def number_schema : ShreddingSchema?
          return ShreddingSchema.int64 if @decimals == 0
          digits = @whole + @scale
          # Fall back to the integers, or to the scale that leaves room for all of them.
          precision = digits <= 9 ? 9 : (digits <= 18 ? 18 : 38)
          ShreddingSchema.decimal(precision, Math.min(@scale, 38))
        end
      end

      def initialize(@max_depth : Int32)
        @root = Shape.new
      end

      def add(ref : VariantRef) : Nil
        @root.add(ref, @max_depth)
      end

      def schema(min_presence : Float64, max_columns : Int32) : ShreddingSchema
        budget = max_columns
        @root.schema(@root.total, min_presence, pointerof(budget)) || ShreddingSchema.untyped
      end
    end
  end
end
