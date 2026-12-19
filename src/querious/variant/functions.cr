require "querious-columnar"
require "querious-engine"
require "./metadata"
require "./encoder"
require "./ref"

module Querious
  module Variant
    # Registers vectorized SQL Variant UDFs on a `Querious::Session`:
    # - `to_variant(json_str)` -> `BinaryView`
    # - `variant_get(v, path)` -> `BinaryView`
    # - `variant_get_str(v, path)` -> `Utf8View`
    # - `variant_get_int(v, path)` -> `Int64`
    # - `variant_get_float(v, path)` -> `Float64`
    # - `variant_get_bool(v, path)` -> `Boolean`
    # - `variant_type(v [, path])` -> `Utf8View`
    # - `variant_to_json(v)` -> `Utf8View`
    # - `is_variant_null(v [, path])` -> `Boolean`
    module VariantFunctions
      extend self

      def register_all(session : ::Querious::Session) : Nil
        register_to_variant(session)
        register_variant_get(session)
        register_variant_get_str(session)
        register_variant_get_int(session)
        register_variant_get_float(session)
        register_variant_get_bool(session)
        register_variant_type(session)
        register_variant_to_json(session)
        register_is_variant_null(session)
      end

      private def register_to_variant(session : ::Querious::Session) : Nil
        session.register_udf("to_variant", Columnar::DataType.binary_view) do |args, pool|
          unless args.size == 1
            raise ArgumentError.new("to_variant expects 1 argument (json_str), got #{args.size}")
          end
          arr = args[0]
          n = arr.length
          builder = Columnar::BinaryViewArrayBuilder.new(n, pool: pool)
          begin
            if arr.is_a?(Columnar::Utf8ViewArray)
              n.times do |i|
                if arr.null?(i)
                  builder.append_null
                else
                  builder.append(VariantEncoder.encode_json_blob(arr.raw_bytes(i)))
                end
              end
            else
              n.times do |i|
                s = read_string_arg(arr, i)
                if s.nil?
                  builder.append_null
                else
                  builder.append(VariantEncoder.encode_json_blob(s))
                end
              end
            end
            builder.finish
          rescue ex
            builder.release
            raise ex
          end
        end
      end

      private def register_variant_get(session : ::Querious::Session) : Nil
        session.register_udf("variant_get", Columnar::DataType.binary_view) do |args, pool|
          unless args.size == 2
            raise ArgumentError.new("variant_get expects 2 arguments (variant, path), got #{args.size}")
          end
          v_arr = args[0]
          p_arr = args[1]
          n = v_arr.length
          builder = Columnar::BinaryViewArrayBuilder.new(n, pool: pool)
          begin
            n.times do |i|
              ref = resolve_variant_path(v_arr, p_arr, i)
              if ref.nil?
                builder.append_null
              else
                builder.append(ref.to_blob)
              end
            end
            builder.finish
          rescue ex
            builder.release
            raise ex
          end
        end
      end

      private def register_variant_get_str(session : ::Querious::Session) : Nil
        session.register_udf("variant_get_str", Columnar::DataType.utf8_view) do |args, pool|
          unless args.size == 2
            raise ArgumentError.new("variant_get_str expects 2 arguments (variant, path), got #{args.size}")
          end
          v_arr = args[0]
          p_arr = args[1]
          n = v_arr.length
          builder = Columnar::Utf8ViewArrayBuilder.new(n, pool: pool)
          begin
            n.times do |i|
              ref = resolve_variant_path(v_arr, p_arr, i)
              if ref.nil?
                builder.append_null
              elsif b = ref.as_str_bytes
                builder.append_bytes(b)
              elsif d = ref.as_date
                builder.append(d.to_s)
              elsif us = ref.as_timestamp_us
                builder.append(VariantTimestamp.new(us).to_s)
              else
                builder.append_null
              end
            end
            builder.finish
          rescue ex
            builder.release
            raise ex
          end
        end
      end

      private def register_variant_get_int(session : ::Querious::Session) : Nil
        session.register_udf("variant_get_int", Columnar::DataType.int64) do |args, pool|
          unless args.size == 2
            raise ArgumentError.new("variant_get_int expects 2 arguments (variant, path), got #{args.size}")
          end
          v_arr = args[0]
          p_arr = args[1]
          n = v_arr.length
          builder = Columnar::PrimitiveArrayBuilder(Int64).new(n, pool: pool)
          begin
            n.times do |i|
              ref = resolve_variant_path(v_arr, p_arr, i)
              if val = ref.try(&.as_i64)
                builder.append(val)
              else
                builder.append_null
              end
            end
            builder.finish
          rescue ex
            builder.release
            raise ex
          end
        end
      end

      private def register_variant_get_float(session : ::Querious::Session) : Nil
        session.register_udf("variant_get_float", Columnar::DataType.float64) do |args, pool|
          unless args.size == 2
            raise ArgumentError.new("variant_get_float expects 2 arguments (variant, path), got #{args.size}")
          end
          v_arr = args[0]
          p_arr = args[1]
          n = v_arr.length
          builder = Columnar::PrimitiveArrayBuilder(Float64).new(n, pool: pool)
          begin
            n.times do |i|
              ref = resolve_variant_path(v_arr, p_arr, i)
              if val = ref.try(&.as_f64)
                builder.append(val)
              else
                builder.append_null
              end
            end
            builder.finish
          rescue ex
            builder.release
            raise ex
          end
        end
      end

      private def register_variant_get_bool(session : ::Querious::Session) : Nil
        session.register_udf("variant_get_bool", Columnar::DataType.boolean) do |args, pool|
          unless args.size == 2
            raise ArgumentError.new("variant_get_bool expects 2 arguments (variant, path), got #{args.size}")
          end
          v_arr = args[0]
          p_arr = args[1]
          n = v_arr.length
          builder = Columnar::BooleanArrayBuilder.new(n, pool: pool)
          begin
            n.times do |i|
              ref = resolve_variant_path(v_arr, p_arr, i)
              b = ref.try(&.as_bool)
              if b.nil?
                builder.append_null
              else
                builder.append(b)
              end
            end
            builder.finish
          rescue ex
            builder.release
            raise ex
          end
        end
      end

      private def register_variant_type(session : ::Querious::Session) : Nil
        session.register_udf("variant_type", Columnar::DataType.utf8_view) do |args, pool|
          unless args.size == 1 || args.size == 2
            raise ArgumentError.new("variant_type expects 1 or 2 arguments (variant[, path]), got #{args.size}")
          end
          v_arr = args[0]
          p_arr = args.size == 2 ? args[1] : nil
          n = v_arr.length
          builder = Columnar::Utf8ViewArrayBuilder.new(n, pool: pool)
          begin
            n.times do |i|
              ref = p_arr ? resolve_variant_path(v_arr, p_arr, i) : read_variant_ref(v_arr, i)
              if ref.nil?
                builder.append_null
              else
                builder.append(ref.type_name)
              end
            end
            builder.finish
          rescue ex
            builder.release
            raise ex
          end
        end
      end

      private def register_variant_to_json(session : ::Querious::Session) : Nil
        session.register_udf("variant_to_json", Columnar::DataType.utf8_view) do |args, pool|
          unless args.size == 1
            raise ArgumentError.new("variant_to_json expects 1 argument (variant), got #{args.size}")
          end
          v_arr = args[0]
          n = v_arr.length
          builder = Columnar::Utf8ViewArrayBuilder.new(n, pool: pool)
          begin
            n.times do |i|
              ref = read_variant_ref(v_arr, i)
              if ref.nil?
                builder.append_null
              else
                builder.append(ref.to_json)
              end
            end
            builder.finish
          rescue ex
            builder.release
            raise ex
          end
        end
      end

      private def register_is_variant_null(session : ::Querious::Session) : Nil
        session.register_udf("is_variant_null", Columnar::DataType.boolean, nullable: false) do |args, pool|
          unless args.size == 1 || args.size == 2
            raise ArgumentError.new("is_variant_null expects 1 or 2 arguments (variant[, path]), got #{args.size}")
          end
          v_arr = args[0]
          p_arr = args.size == 2 ? args[1] : nil
          n = v_arr.length
          builder = Columnar::BooleanArrayBuilder.new(n, pool: pool)
          begin
            n.times do |i|
              ref = p_arr ? resolve_variant_path(v_arr, p_arr, i) : read_variant_ref(v_arr, i)
              builder.append(ref.nil? || ref.null?)
            end
            builder.finish
          rescue ex
            builder.release
            raise ex
          end
        end
      end

      private def unwrap_row(arr : Columnar::ColumnArray, row : Int32) : {Columnar::ColumnArray, Int32}
        while arr.is_a?(Columnar::ConstantArray)
          arr = arr.value
          row = 0
        end
        {arr, row}
      end

      private def read_string_arg(arr : Columnar::ColumnArray, row : Int32) : String?
        arr, row = unwrap_row(arr, row)
        return nil if arr.is_a?(Columnar::NullColumnArray) || arr.null?(row)
        case arr
        when Columnar::Utf8ViewArray
          String.new(arr.raw_bytes(row))
        when Columnar::DictionaryArray
          arr.value_string_at?(row)
        else
          raise TypeError.new("Expected Utf8View string argument, got #{arr.data_type}")
        end
      end

      private def read_variant_ref(arr : Columnar::ColumnArray, row : Int32) : VariantRef?
        arr, row = unwrap_row(arr, row)
        return nil if arr.is_a?(Columnar::NullColumnArray) || arr.null?(row)
        case arr
        when Columnar::BinaryViewArray
          VariantRef.from_blob(arr.raw_bytes(row))
        else
          raise TypeError.new("Expected BinaryView Variant argument, got #{arr.data_type}")
        end
      end

      private def resolve_variant_path(
        v_arr : Columnar::ColumnArray,
        p_arr : Columnar::ColumnArray,
        row : Int32,
      ) : VariantRef?
        ref = read_variant_ref(v_arr, row)
        return nil unless ref
        path = read_string_arg(p_arr, row)
        return nil unless path
        ref.get_path(path)
      end
    end
  end
end
