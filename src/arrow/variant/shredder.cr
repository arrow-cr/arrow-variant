require "arrow-array"
require "./metadata"
require "./encoder"
require "./ref"

module Arrow
  module Variant
    # Specification for one shredded typed subcolumn extracted from a Variant column.
    struct ShreddedFieldSpec
      getter path : String
      getter segments : Array(String)
      getter data_type : Arrow::DataType

      def initialize(path : String, @data_type : Arrow::DataType)
        @path = ShreddedFieldSpec.normalize_path(path)
        raise ArgumentError.new("Shredded field path cannot be empty") if @path.empty?
        @segments = @path.split('.')
        unless @data_type.kind.int64? || @data_type.kind.float64? || @data_type.kind.utf8_view? || @data_type.kind.boolean?
          raise ArgumentError.new("Unsupported shredded subcolumn type: #{@data_type} (supported: Int64, Float64, Utf8View, Boolean)")
        end
      end

      def self.normalize_path(raw : String) : String
        p = raw.strip
        p = p[1..] if p.starts_with?('$')
        p = p[1..] if p.starts_with?('.')
        p
      end
    end

    # Per-subcolumn min/max zone-map statistics enabling predicate pruning
    # (`can_prune_eq?` / `can_prune_range?`) before decoding any row data.
    struct SubcolumnStats
      getter path : String
      getter data_type : Arrow::DataType
      getter null_count : Int32
      getter non_null_count : Int32
      getter? has_residual_fallback : Bool
      getter min_i64 : Int64?
      getter max_i64 : Int64?
      getter min_f64 : Float64?
      getter max_f64 : Float64?
      getter min_str : String?
      getter max_str : String?
      getter min_bool : Bool?
      getter max_bool : Bool?

      def initialize(
        @path : String,
        @data_type : Arrow::DataType,
        @null_count : Int32,
        @non_null_count : Int32,
        @has_residual_fallback : Bool = false,
        @min_i64 : Int64? = nil,
        @max_i64 : Int64? = nil,
        @min_f64 : Float64? = nil,
        @max_f64 : Float64? = nil,
        @min_str : String? = nil,
        @max_str : String? = nil,
        @min_bool : Bool? = nil,
        @max_bool : Bool? = nil,
      )
      end

      # Returns `true` if `col == value` is guaranteed to match ZERO rows in this batch.
      def can_prune_eq?(value : Int64 | Float64 | String | Bool) : Bool
        return false if @has_residual_fallback
        return true if @non_null_count == 0

        case value
        when Int64
          if @data_type.kind.int64?
            min_v = @min_i64
            max_v = @max_i64
            return false unless min_v && max_v
            value < min_v || value > max_v
          elsif @data_type.kind.float64?
            min_v = @min_f64
            max_v = @max_f64
            return false unless min_v && max_v
            vf = value.to_f64
            vf < min_v || vf > max_v
          else
            true
          end
        when Float64
          return true if value.nan?
          if @data_type.kind.float64?
            min_v = @min_f64
            max_v = @max_f64
            return false unless min_v && max_v
            value < min_v || value > max_v
          elsif @data_type.kind.int64?
            min_v = @min_i64
            max_v = @max_i64
            return false unless min_v && max_v
            value < min_v.to_f64 || value > max_v.to_f64
          else
            true
          end
        when String
          return true unless @data_type.kind.utf8_view?
          min_v = @min_str
          max_v = @max_str
          return false unless min_v && max_v
          BinaryUtil.compare_bytes(value.to_slice, min_v.to_slice) < 0 ||
            BinaryUtil.compare_bytes(value.to_slice, max_v.to_slice) > 0
        when Bool
          return true unless @data_type.kind.boolean?
          min_v = @min_bool
          max_v = @max_bool
          return false if min_v.nil? || max_v.nil?
          (value == false && min_v == true) || (value == true && max_v == false)
        else
          false
        end
      end

      # Returns `true` if the range predicate `[min, max]` (inclusive/exclusive)
      # is guaranteed to match ZERO rows in this batch.
      def can_prune_range?(
        min : Int64 | Float64 | String | Nil = nil,
        max : Int64 | Float64 | String | Nil = nil,
        min_inclusive : Bool = true,
        max_inclusive : Bool = true,
      ) : Bool
        return false if @has_residual_fallback
        return true if @non_null_count == 0

        if @data_type.kind.int64?
          lo = @min_i64
          hi = @max_i64
          return false unless lo && hi
          case min
          when Int64
            return true if min_inclusive ? (hi < min) : (hi <= min)
          when Float64
            return true if min_inclusive ? (hi.to_f64 < min) : (hi.to_f64 <= min)
          end
          case max
          when Int64
            return true if max_inclusive ? (lo > max) : (lo >= max)
          when Float64
            return true if max_inclusive ? (lo.to_f64 > max) : (lo.to_f64 >= max)
          end
          false
        elsif @data_type.kind.float64?
          lo = @min_f64
          hi = @max_f64
          return false unless lo && hi
          case min
          when Float64
            return true if min_inclusive ? (hi < min) : (hi <= min)
          when Int64
            return true if min_inclusive ? (hi < min.to_f64) : (hi <= min.to_f64)
          end
          case max
          when Float64
            return true if max_inclusive ? (lo > max) : (lo >= max)
          when Int64
            return true if max_inclusive ? (lo > max.to_f64) : (lo >= max.to_f64)
          end
          false
        elsif @data_type.kind.utf8_view?
          lo = @min_str
          hi = @max_str
          return false unless lo && hi
          if min.is_a?(String)
            cmp = BinaryUtil.compare_bytes(hi.to_slice, min.to_slice)
            return true if min_inclusive ? (cmp < 0) : (cmp <= 0)
          end
          if max.is_a?(String)
            cmp = BinaryUtil.compare_bytes(lo.to_slice, max.to_slice)
            return true if max_inclusive ? (cmp > 0) : (cmp >= 0)
          end
          false
        else
          false
        end
      end
    end

    # Columnar Parquet / Iceberg v3 shredded Variant representation combining:
    # - Typed off-GC `Arrow` subcolumns (`Int64Array`, `Float64Array`,
    #   `Utf8ViewArray`, `BooleanArray`) for hot paths
    # - Per-subcolumn min/max zone-map statistics (`SubcolumnStats`)
    # - Residual unshredded binary `Variant` column (`BinaryViewArray`) so
    #   reconstruction is 100% lossless even for sparse fields or type mismatches
    #
    # Call `#release` when finished to return all off-GC buffers to `MemoryPool`.
    class ShreddedVariantColumn
      getter length : Int32
      getter specs : Array(ShreddedFieldSpec)
      getter subcolumns : Hash(String, Arrow::ColumnArray)
      getter stats : Hash(String, SubcolumnStats)
      getter residual : Arrow::BinaryViewArray

      @row_nulls : Set(Int32)
      @released = false

      def initialize(
        @length : Int32,
        @specs : Array(ShreddedFieldSpec),
        @subcolumns : Hash(String, Arrow::ColumnArray),
        @stats : Hash(String, SubcolumnStats),
        @residual : Arrow::BinaryViewArray,
        @row_nulls : Set(Int32) = Set(Int32).new,
      )
      end

      # Returns the typed `Arrow::ColumnArray` for `path` (e.g. `"user.id"` or `"$.user.id"`),
      # or `nil` if `path` was not shredded into a typed subcolumn.
      def get_path_column(path : String) : Arrow::ColumnArray?
        @subcolumns[ShreddedFieldSpec.normalize_path(path)]?
      end

      def stats_for(path : String) : SubcolumnStats?
        @stats[ShreddedFieldSpec.normalize_path(path)]?
      end

      def shredded_paths : Array(String)
        @specs.map(&.path)
      end

      def can_prune_eq?(path : String, value : Int64 | Float64 | String | Bool) : Bool
        st = stats_for(path)
        return false unless st
        st.can_prune_eq?(value)
      end

      def can_prune_range?(
        path : String,
        min : Int64 | Float64 | String | Nil = nil,
        max : Int64 | Float64 | String | Nil = nil,
        min_inclusive : Bool = true,
        max_inclusive : Bool = true,
      ) : Bool
        st = stats_for(path)
        return false unless st
        st.can_prune_range?(min, max, min_inclusive: min_inclusive, max_inclusive: max_inclusive)
      end

      # Losslessly reconstructs row `row` into a `VariantValue` (or `nil` for SQL NULL rows)
      # by merging typed shredded subcolumns with the residual binary Variant.
      def reconstruct_value(row : Int32) : VariantValue?
        if row < 0 || row >= @length
          raise IndexOutOfBoundsError.new("Row #{row} out of bounds for ShreddedVariantColumn length #{@length}")
        end
        return nil if @row_nulls.includes?(row)

        base_obj : Hash(String, VariantValue)? = nil
        if !@residual.null?(row)
          res_val = VariantRef.from_blob(@residual.raw_bytes(row)).to_value
          if h = res_val.raw.as?(Hash(String, VariantValue))
            base_obj = h
          else
            # Non-object root value (array or primitive) stored directly in residual.
            return res_val
          end
        end

        obj = base_obj || {} of String => VariantValue
        @specs.each do |spec|
          col = @subcolumns[spec.path]
          next if col.null?(row)
          val = read_subcolumn_value(col, row)
          insert_nested(obj, spec.segments, val)
        end
        VariantValue.new(obj)
      end

      # Losslessly reconstructs row `row` as canonical JSON (or `nil` for SQL NULL rows).
      def reconstruct_json(row : Int32) : String?
        val = reconstruct_value(row)
        return nil unless val
        meta, bytes = VariantEncoder.encode(val)
        VariantRef.new(meta, bytes).to_json
      end

      # Losslessly reconstructs row `row` as a self-contained framed `VariantBlob`.
      def reconstruct_blob(row : Int32) : Bytes?
        val = reconstruct_value(row)
        return nil unless val
        VariantEncoder.encode_blob(val)
      end

      # Releases all off-GC typed subcolumns and the residual `BinaryViewArray`. Idempotent.
      def release : Nil
        return if @released
        @released = true
        @subcolumns.each_value(&.release)
        @subcolumns.clear
        @residual.release
      end

      private def read_subcolumn_value(col : Arrow::ColumnArray, row : Int32) : VariantValue
        case col
        when Arrow::Int64Array    then VariantValue.new(col.raw_value(row))
        when Arrow::Float64Array  then VariantValue.new(col.raw_value(row))
        when Arrow::Utf8ViewArray then VariantValue.new(String.new(col.raw_bytes(row)))
        when Arrow::BooleanArray  then VariantValue.new(col.raw_value(row))
        else
          raise VariantError.new("Unsupported shredded subcolumn array: #{col.class}")
        end
      end

      private def insert_nested(root : Hash(String, VariantValue), segments : Array(String), val : VariantValue) : Nil
        cur = root
        (segments.size - 1).times do |i|
          seg = segments[i]
          existing = cur[seg]?
          if existing && (sub = existing.raw.as?(Hash(String, VariantValue)))
            cur = sub
          else
            sub = {} of String => VariantValue
            cur[seg] = VariantValue.new(sub)
            cur = sub
          end
        end
        cur[segments.last] = val
      end
    end

    # Shreds a batch of Binary `Variant` blobs into a `ShreddedVariantColumn`
    # using either an explicit schema or automatic hot-key schema inference.
    #
    # ```
    # blobs = [
    #   Arrow::Variant::VariantEncoder.encode_json_blob(%({"id":1,"name":"a"})),
    #   Arrow::Variant::VariantEncoder.encode_json_blob(%({"id":2,"name":"b"})),
    # ] of Bytes?
    #
    # shredded = Arrow::Variant::VariantShredder.shred(blobs)
    # begin
    #   puts shredded.can_prune_eq?("id", 99_i64) # => true
    #   puts shredded.reconstruct_json(0)         # => {"id":1,"name":"a"}
    # ensure
    #   shredded.release
    # end
    # ```
    module VariantShredder
      extend self

      private class KeyTypeTracker
        property count : Int32 = 0
        property has_int : Bool = false
        property has_float : Bool = false
        property has_str : Bool = false
        property has_bool : Bool = false
        property has_other : Bool = false

        def record(ref : VariantRef) : Nil
          return if ref.null?
          @count += 1
          case ref.type
          when VariantType::Int8, VariantType::Int16, VariantType::Int32, VariantType::Int64
            @has_int = true
          when VariantType::Float32, VariantType::Float64
            @has_float = true
          when VariantType::String
            @has_str = true
          when VariantType::Boolean
            @has_bool = true
          else
            @has_other = true
          end
        end

        def inferred_type : Arrow::DataType?
          return nil if @has_other
          kinds = 0
          kinds += 1 if @has_int || @has_float
          kinds += 1 if @has_str
          kinds += 1 if @has_bool
          return nil unless kinds == 1

          if @has_float
            Arrow::DataType.float64
          elsif @has_int
            Arrow::DataType.int64
          elsif @has_str
            Arrow::DataType.utf8_view
          elsif @has_bool
            Arrow::DataType.boolean
          else
            nil
          end
        end
      end

      # Auto-infers hot shredded field specifications from a batch of Variant blobs.
      def infer_schema(
        blobs : Enumerable(Bytes?),
        min_presence_ratio : Float64 = 0.5,
        max_fields : Int32 = 32,
        max_depth : Int32 = 2,
      ) : Array(ShreddedFieldSpec)
        trackers = {} of String => KeyTypeTracker
        object_rows = 0

        blobs.each do |blob|
          next unless blob
          ref = VariantRef.from_blob(blob)
          next unless ref.basic_type.object?
          object_rows += 1
          scan_object_keys(ref, "", 1, max_depth, trackers)
        end

        return [] of ShreddedFieldSpec if object_rows == 0
        min_count = Math.max(1, (object_rows.to_f64 * min_presence_ratio).ceil.to_i32)

        candidates = [] of {String, Arrow::DataType, Int32}
        trackers.each do |path, tr|
          next if tr.count < min_count
          if dt = tr.inferred_type
            candidates << {path, dt, tr.count}
          end
        end

        # Prefer highest-frequency keys, breaking ties lexicographically.
        candidates.sort! do |a, b|
          cmp = b[2] <=> a[2]
          cmp == 0 ? (a[0] <=> b[0]) : cmp
        end

        chosen = candidates.first(max_fields)
        chosen.sort_by!(&.[0])
        chosen.map { |(path, dt, _)| ShreddedFieldSpec.new(path, dt) }
      end

      # Shreds an `Enumerable(Bytes?)` of framed `VariantBlob`s into typed
      # `Arrow` subcolumns + residual `BinaryViewArray`.
      def shred(
        blobs : Enumerable(Bytes?),
        schema : Array(ShreddedFieldSpec)? = nil,
        pool : Arrow::MemoryPool = Arrow::MemoryPool.default,
        min_presence_ratio : Float64 = 0.5,
        max_fields : Int32 = 32,
        max_depth : Int32 = 2,
      ) : ShreddedVariantColumn
        arr = blobs.is_a?(Array(Bytes?)) ? blobs : blobs.to_a
        specs = schema || infer_schema(arr, min_presence_ratio: min_presence_ratio, max_fields: max_fields, max_depth: max_depth)
        shred_rows(arr.size, specs, pool) { |i| arr[i] }
      end

      # Shreds a `Arrow::BinaryViewArray` of framed `VariantBlob`s directly.
      def shred(
        col : Arrow::BinaryViewArray,
        schema : Array(ShreddedFieldSpec)? = nil,
        pool : Arrow::MemoryPool = Arrow::MemoryPool.default,
        min_presence_ratio : Float64 = 0.5,
        max_fields : Int32 = 32,
        max_depth : Int32 = 2,
      ) : ShreddedVariantColumn
        specs = schema || begin
          sample = Array(Bytes?).new(col.length) { |i| col.null?(i) ? nil : col.raw_bytes(i) }
          infer_schema(sample, min_presence_ratio: min_presence_ratio, max_fields: max_fields, max_depth: max_depth)
        end
        shred_rows(col.length, specs, pool) { |i| col.null?(i) ? nil : col.raw_bytes(i) }
      end

      private class SubcolumnBuilderState
        getter spec : ShreddedFieldSpec
        getter i64_builder : Arrow::PrimitiveArrayBuilder(Int64)?
        getter f64_builder : Arrow::PrimitiveArrayBuilder(Float64)?
        getter str_builder : Arrow::Utf8ViewArrayBuilder?
        getter bool_builder : Arrow::BooleanArrayBuilder?

        property null_count : Int32 = 0
        property non_null_count : Int32 = 0
        property has_residual_fallback : Bool = false
        property min_i64 : Int64? = nil
        property max_i64 : Int64? = nil
        property min_f64 : Float64? = nil
        property max_f64 : Float64? = nil
        property min_str : String? = nil
        property max_str : String? = nil
        property min_bool : Bool? = nil
        property max_bool : Bool? = nil

        def initialize(@spec : ShreddedFieldSpec, capacity : Int32, pool : Arrow::MemoryPool)
          case @spec.data_type.kind
          when Arrow::TypeKind::Int64
            @i64_builder = Arrow::PrimitiveArrayBuilder(Int64).new(capacity, pool: pool)
          when Arrow::TypeKind::Float64
            @f64_builder = Arrow::PrimitiveArrayBuilder(Float64).new(capacity, pool: pool)
          when Arrow::TypeKind::Utf8View
            @str_builder = Arrow::Utf8ViewArrayBuilder.new(capacity, pool: pool)
          when Arrow::TypeKind::Boolean
            @bool_builder = Arrow::BooleanArrayBuilder.new(capacity, pool: pool)
          else
            raise ArgumentError.new("Unsupported shredded type: #{@spec.data_type}")
          end
        end

        def append_null : Nil
          @null_count += 1
          @i64_builder.try(&.append_null)
          @f64_builder.try(&.append_null)
          @str_builder.try(&.append_null)
          @bool_builder.try(&.append_null)
        end

        # Attempts to append `ref` into the typed subcolumn.
        # Returns `true` if shredded cleanly (value consumed), or `false` if the
        # value's runtime type does not match (caller retains it in residual!).
        def try_append(ref : VariantRef) : Bool
          return false if ref.null?
          case @spec.data_type.kind
          when Arrow::TypeKind::Int64
            if v = ref.as_i64
              @i64_builder.not_nil!.append(v)
              @non_null_count += 1
              @min_i64 = (cur = @min_i64) ? Math.min(cur, v) : v
              @max_i64 = (cur = @max_i64) ? Math.max(cur, v) : v
              true
            else
              false
            end
          when Arrow::TypeKind::Float64
            if v = ref.as_f64
              return false if v.nan?
              @f64_builder.not_nil!.append(v)
              @non_null_count += 1
              @min_f64 = (cur = @min_f64) ? Math.min(cur, v) : v
              @max_f64 = (cur = @max_f64) ? Math.max(cur, v) : v
              true
            else
              false
            end
          when Arrow::TypeKind::Utf8View
            if b = ref.as_str_bytes
              @str_builder.not_nil!.append_bytes(b)
              @non_null_count += 1
              cur_min = @min_str
              if cur_min.nil? || BinaryUtil.compare_bytes(b, cur_min.to_slice) < 0
                @min_str = String.new(b)
              end
              cur_max = @max_str
              if cur_max.nil? || BinaryUtil.compare_bytes(b, cur_max.to_slice) > 0
                @max_str = String.new(b)
              end
              true
            else
              false
            end
          when Arrow::TypeKind::Boolean
            b = ref.as_bool
            if !b.nil?
              @bool_builder.not_nil!.append(b)
              @non_null_count += 1
              @min_bool = (cur = @min_bool).nil? ? b : (cur && b)
              @max_bool = (cur = @max_bool).nil? ? b : (cur || b)
              true
            else
              false
            end
          else
            false
          end
        end

        def finish : {Arrow::ColumnArray, SubcolumnStats}
          arr : Arrow::ColumnArray = if b = @i64_builder
            b.finish
          elsif b = @f64_builder
            b.finish
          elsif b = @str_builder
            b.finish
          else
            @bool_builder.not_nil!.finish
          end
          st = SubcolumnStats.new(
            path: @spec.path,
            data_type: @spec.data_type,
            null_count: @null_count,
            non_null_count: @non_null_count,
            has_residual_fallback: @has_residual_fallback,
            min_i64: @min_i64,
            max_i64: @max_i64,
            min_f64: @min_f64,
            max_f64: @max_f64,
            min_str: @min_str,
            max_str: @max_str,
            min_bool: @min_bool,
            max_bool: @max_bool,
          )
          {arr, st}
        end

        def release : Nil
          @i64_builder.try(&.release)
          @f64_builder.try(&.release)
          @str_builder.try(&.release)
          @bool_builder.try(&.release)
        end
      end

      private def shred_rows(
        row_count : Int32,
        specs : Array(ShreddedFieldSpec),
        pool : Arrow::MemoryPool,
        & : Int32 -> Bytes?
      ) : ShreddedVariantColumn
        builders = Array(SubcolumnBuilderState).new(specs.size)
        residual_builder : Arrow::BinaryViewArrayBuilder? = nil
        finished_cols = {} of String => Arrow::ColumnArray
        finished_stats = {} of String => SubcolumnStats
        row_nulls = Set(Int32).new

        # Build a prefix tree of shredded paths so we can filter residuals cleanly
        spec_by_path = {} of String => Int32
        specs.each_with_index { |s, idx| spec_by_path[s.path] = idx }

        begin
          specs.each { |s| builders << SubcolumnBuilderState.new(s, Math.max(16, row_count), pool) }
          residual_builder = Arrow::BinaryViewArrayBuilder.new(Math.max(16, row_count), pool: pool)

          row_count.times do |r|
            blob = yield r
            if blob.nil?
              row_nulls.add(r)
              builders.each(&.append_null)
              residual_builder.append_null
              next
            end

            ref = VariantRef.from_blob(blob)
            unless ref.basic_type.object?
              builders.each do |b|
                b.append_null
                b.has_residual_fallback = true
              end
              residual_builder.append(blob)
              next
            end

            # Track which shredded paths were successfully extracted into typed columns
            shredded_ok = Set(String).new
            specs.each_with_index do |spec, idx|
              b = builders[idx]
              target = lookup_segments(ref, spec.segments)
              if target.nil?
                b.append_null
              elsif b.try_append(target)
                shredded_ok.add(spec.path)
              else
                # Explicit JSON null or type mismatch: keep in residual for lossless reconstruction!
                b.append_null
                b.has_residual_fallback = true unless target.null?
              end
            end

            residual_val = build_residual_object(ref, "", shredded_ok)
            if residual_val.empty?
              residual_builder.append_null
            else
              residual_builder.append(VariantEncoder.encode_blob(VariantValue.new(residual_val)))
            end
          end

          builders.each do |b|
            arr, st = b.finish
            finished_cols[b.spec.path] = arr
            finished_stats[b.spec.path] = st
          end
          res_arr = residual_builder.finish
          residual_builder = nil
          ShreddedVariantColumn.new(row_count, specs, finished_cols, finished_stats, res_arr, row_nulls)
        rescue ex
          finished_cols.each_value(&.release)
          builders.each(&.release)
          residual_builder.try(&.release)
          raise ex
        end
      end

      private def scan_object_keys(
        ref : VariantRef,
        prefix : String,
        depth : Int32,
        max_depth : Int32,
        trackers : Hash(String, KeyTypeTracker),
      ) : Nil
        ref.each_field do |k, v|
          path = prefix.empty? ? k : "#{prefix}.#{k}"
          if v.basic_type.object? && depth < max_depth
            scan_object_keys(v, path, depth + 1, max_depth, trackers)
          else
            tr = trackers[path] ||= KeyTypeTracker.new
            tr.record(v)
          end
        end
      end

      private def lookup_segments(ref : VariantRef, segments : Array(String)) : VariantRef?
        cur : VariantRef = ref
        segments.each do |seg|
          nxt = cur.get(seg)
          return nil unless nxt
          cur = nxt
        end
        cur
      end

      private def build_residual_object(
        ref : VariantRef,
        prefix : String,
        shredded_ok : Set(String),
      ) : Hash(String, VariantValue)
        out = {} of String => VariantValue
        ref.each_field do |k, v|
          path = prefix.empty? ? k : "#{prefix}.#{k}"
          next if shredded_ok.includes?(path)
          if v.basic_type.object? && has_shredded_descendant?(path, shredded_ok)
            sub = build_residual_object(v, path, shredded_ok)
            out[k] = VariantValue.new(sub) unless sub.empty?
          else
            out[k] = v.to_value
          end
        end
        out
      end

      private def has_shredded_descendant?(prefix : String, shredded_ok : Set(String)) : Bool
        dot_prefix = "#{prefix}."
        shredded_ok.any?(&.starts_with?(dot_prefix))
      end
    end
  end
end
