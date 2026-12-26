require "arrow-array"
require "./metadata"
require "./encoder"
require "./ref"

module Arrow
  module Variant
    # Specification for one shredded typed subcolumn extracted from a Variant column.
    #
    # Supported subcolumn Arrow types are `Int64`, `Float64`, `Utf8View`, and `Boolean`.
    #
    # ```
    # spec = Arrow::Variant::ShreddedFieldSpec.new("$.user.id", Arrow::DataType.int64)
    # puts spec.path     # => "user.id"
    # puts spec.segments # => ["user", "id"]
    # ```
    struct ShreddedFieldSpec
      # Normalized dot-delimited field path (without leading `"$."`).
      getter path : String
      # Individual nested object key segments derived from `#path`.
      getter segments : Array(String)
      # Target Arrow column type (`Int64`, `Float64`, `Utf8View`, or `Boolean`).
      getter data_type : Arrow::DataType

      # Creates a `ShreddedFieldSpec` for `path` with target Arrow `data_type`.
      #
      # Normalizes `path` via `.normalize_path` and raises `ArgumentError` if the
      # path is empty or `data_type` is not one of `Int64`, `Float64`, `Utf8View`,
      # or `Boolean`.
      def initialize(path : String, @data_type : Arrow::DataType)
        @path = ShreddedFieldSpec.normalize_path(path)
        raise ArgumentError.new("Shredded field path cannot be empty") if @path.empty?
        @segments = @path.split('.')
        unless @data_type.kind.int64? || @data_type.kind.float64? || @data_type.kind.utf8_view? || @data_type.kind.boolean?
          raise ArgumentError.new("Unsupported shredded subcolumn type: #{@data_type} (supported: Int64, Float64, Utf8View, Boolean)")
        end
      end

      # Normalizes a raw field path by trimming whitespace and stripping any
      # leading `"$"` or `"$."` JSONPath prefix.
      def self.normalize_path(raw : String) : String
        p = raw.strip
        p = p[1..] if p.starts_with?('$')
        p = p[1..] if p.starts_with?('.')
        p
      end
    end

    # Per-subcolumn min/max zone-map statistics enabling predicate pruning
    # (`can_prune_eq?` / `can_prune_range?`) before decoding any row data.
    #
    # ```
    # stats = Arrow::Variant::SubcolumnStats.new(
    #   path: "user.id",
    #   data_type: Arrow::DataType.int64,
    #   null_count: 0,
    #   non_null_count: 4,
    #   min_i64: 101_i64,
    #   max_i64: 300_i64,
    # )
    # puts stats.can_prune_eq?(50_i64)                        # => true
    # puts stats.can_prune_range?(min: 301_i64)               # => true
    # puts stats.can_prune_range?(min: 200_i64, max: 250_i64) # => false
    # ```
    struct SubcolumnStats
      # Normalized dot-delimited path of this shredded subcolumn.
      getter path : String
      # Arrow data type of the shredded subcolumn.
      getter data_type : Arrow::DataType
      # Count of `NULL` entries in the typed subcolumn.
      getter null_count : Int32
      # Count of non-`NULL` entries stored in the typed subcolumn.
      getter non_null_count : Int32
      # Whether any row experienced a runtime type mismatch or non-object root
      # retained in the residual column (disabling zone-map pruning for soundness).
      getter? has_residual_fallback : Bool
      # Minimum observed `Int64` value (when `#data_type` is `Int64`).
      getter min_i64 : Int64?
      # Maximum observed `Int64` value (when `#data_type` is `Int64`).
      getter max_i64 : Int64?
      # Minimum observed `Float64` value (when `#data_type` is `Float64`).
      getter min_f64 : Float64?
      # Maximum observed `Float64` value (when `#data_type` is `Float64`).
      getter max_f64 : Float64?
      # Lexicographically minimum UTF-8 `String` value (when `#data_type` is `Utf8View`).
      getter min_str : String?
      # Lexicographically maximum UTF-8 `String` value (when `#data_type` is `Utf8View`).
      getter max_str : String?
      # Minimum observed `Bool` value (`false < true`, when `#data_type` is `Boolean`).
      getter min_bool : Bool?
      # Maximum observed `Bool` value (`false < true`, when `#data_type` is `Boolean`).
      getter max_bool : Bool?

      # Creates a `SubcolumnStats` record from computed null counts and typed min/max bounds.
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
            return true if hi.to_f64 < min || (!min_inclusive && exact?(hi) && hi.to_f64 == min)
          end
          case max
          when Int64
            return true if max_inclusive ? (lo > max) : (lo >= max)
          when Float64
            return true if lo.to_f64 > max || (!max_inclusive && exact?(lo) && lo.to_f64 == max)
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
            return true if hi < min.to_f64 || (!min_inclusive && exact?(min) && hi == min.to_f64)
          end
          case max
          when Float64
            return true if max_inclusive ? (lo > max) : (lo >= max)
          when Int64
            return true if lo > max.to_f64 || (!max_inclusive && exact?(max) && lo == max.to_f64)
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

      # Returns `true` if `value` survives conversion to `Float64` unchanged for sure.
      private def exact?(value : Int64) : Bool
        -9_007_199_254_740_992_i64 <= value <= 9_007_199_254_740_992_i64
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
    #
    # ```
    # blobs = [
    #   Arrow::Variant::VariantEncoder.encode_json_blob(%({"user":{"id":101},"extra":"a"})),
    #   Arrow::Variant::VariantEncoder.encode_json_blob(%({"user":{"id":205}})),
    # ] of Bytes?
    #
    # col = Arrow::Variant::VariantShredder.shred(blobs)
    # begin
    #   ids = col.get_path_column("$.user.id").as(Arrow::Int64Array)
    #   puts ids.to_a                             # => [101, 205]
    #   puts col.can_prune_eq?("user.id", 50_i64) # => true
    #   puts col.reconstruct_json(0)              # => {"extra":"a","user":{"id":101}}
    # ensure
    #   col.release
    # end
    # ```
    class ShreddedVariantColumn
      # Total number of rows in this column batch.
      getter length : Int32
      # Ordered list of `ShreddedFieldSpec` entries extracted into typed subcolumns.
      getter specs : Array(ShreddedFieldSpec)
      # Map from normalized field path to its typed off-GC `Arrow::ColumnArray`.
      getter subcolumns : Hash(String, Arrow::ColumnArray)
      # Map from normalized field path to its `SubcolumnStats` zone-map metadata.
      getter stats : Hash(String, SubcolumnStats)
      # Residual unshredded Binary Variant blobs (`NULL` for fully shredded rows).
      getter residual : Arrow::BinaryViewArray

      @row_nulls : Set(Int32)
      @released = false

      # Creates a `ShreddedVariantColumn` from shredded typed subcolumns,
      # zone-map statistics, a residual `BinaryViewArray`, and an optional set
      # of SQL `NULL` row indices.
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

      # Returns the `SubcolumnStats` for `path` (accepting `"user.id"` or `"$.user.id"`),
      # or `nil` if `path` was not shredded.
      def stats_for(path : String) : SubcolumnStats?
        @stats[ShreddedFieldSpec.normalize_path(path)]?
      end

      # Returns the normalized field paths of all shredded subcolumns in spec order.
      def shredded_paths : Array(String)
        @specs.map(&.path)
      end

      # Returns `true` if `path == value` is guaranteed to match zero rows based
      # on zone-map statistics; returns `false` if `path` is unshredded or has
      # residual fallback.
      def can_prune_eq?(path : String, value : Int64 | Float64 | String | Bool) : Bool
        st = stats_for(path)
        return false unless st
        st.can_prune_eq?(value)
      end

      # Returns `true` if the range predicate on `path` is guaranteed to match
      # zero rows based on zone-map statistics; returns `false` if `path` is
      # unshredded or has residual fallback.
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
      ensure
        Arrow.keep_alive(self)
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
      ensure
        Arrow.keep_alive(col)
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
      #
      # ```
      # blobs = [
      #   Arrow::Variant::VariantEncoder.encode_json_blob(%({"event":"click","user":{"id":1}})),
      #   Arrow::Variant::VariantEncoder.encode_json_blob(%({"event":"view","user":{"id":2}})),
      # ] of Bytes?
      # specs = Arrow::Variant::VariantShredder.infer_schema(blobs)
      # puts specs.map(&.path) # => ["event", "user.id"]
      # ```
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
          # A path such as "$id" would address another key once normalized.
          next unless ShreddedFieldSpec.normalize_path(path) == path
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
            if v = lossless_f64(ref)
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

        # Decimals and integers beyond 2**53 stay in the residual, because a
        # Float64 column could not reproduce them.
        private def lossless_f64(ref : VariantRef) : Float64?
          if i = ref.as_i64
            return nil unless -9_007_199_254_740_992_i64 <= i <= 9_007_199_254_740_992_i64
          elsif ref.type.decimal?
            return nil
          end
          ref.as_f64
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
        specs.each_with_index do |s, idx|
          raise ArgumentError.new("Duplicate shredded field path #{s.path.inspect}") if spec_by_path.has_key?(s.path)
          spec_by_path[s.path] = idx
        end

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
          next unless path_segment?(k)
          path = prefix.empty? ? k : "#{prefix}.#{k}"
          if v.basic_type.object? && depth < max_depth
            scan_object_keys(v, path, depth + 1, max_depth, trackers)
          else
            tr = trackers[path] ||= KeyTypeTracker.new
            tr.record(v)
          end
        end
      end

      # Returns `true` if `key` can be a segment of a dotted `ShreddedFieldSpec#path`.
      private def path_segment?(key : String) : Bool
        !key.empty? && !key.includes?('.')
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
          unless path_segment?(k)
            out[k] = v.to_value
            next
          end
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
