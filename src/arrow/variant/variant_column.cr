require "arrow-array"
require "./encoder"
require "./ref"
require "./shredder"
require "./shredding/schema"
require "./shredding/schema_inference"
require "./shredding/shredded_builder"
require "./shredding/shredded_reader"

module Arrow
  module Variant
    # Column of Variant values in the layout that Parquet and the
    # `arrow.parquet.variant` extension type of Arrow use: a struct of `metadata`,
    # `value` and, if the column is shredded, `typed_value`.
    #
    # Shredding moves the parts of the values that share a type into typed columns,
    # as the Parquet Variant Shredding specification describes. Values of other
    # types and other fields stay in the binary `value` columns, so nothing is lost.
    #
    # Reading a row uses a buffer of the column. Threads that read at the same time
    # need a column each, for example `VariantColumn.over(storage)`.
    #
    # ```
    # alias V = Arrow::Variant
    # column = V::VariantColumn.from_json([%({"id":1,"tag":"a"}), %({"id":"x"}), nil])
    # shredded = column.shred(V::ShreddingSchema.object({"id" => V::ShreddingSchema.int64}))
    # begin
    #   puts shredded.typed_value("id").as(Arrow::Int64Array).to_a # => [1, nil, nil]
    #   puts shredded[0].try(&.to_json)                            # => {"id":1,"tag":"a"}
    #   puts shredded[1].try(&.to_json)                            # => {"id":"x"}
    #   puts shredded[2]                                           # => nil
    # ensure
    #   shredded.release
    #   column.release
    # end
    # ```
    class VariantColumn
      include Enumerable(VariantRef?)

      # Name of the Arrow extension type of a Variant column.
      EXTENSION_NAME = "arrow.parquet.variant"

      # The struct array of `metadata`, `value` and `typed_value`.
      getter storage : StructArray
      # Which parts of the values `typed_value` holds.
      getter schema : ShreddingSchema

      @reader : ShreddedReader
      @released = false

      # Wraps `storage` and takes ownership of it once it returns, like the constructors of
      # arrays. If it raises, because `storage` is not a Variant column, the caller still
      # has to release `storage`. `VariantColumn.new(array.retain)` would leak then, so use
      # `.over` for storage that somebody else owns.
      #
      # `schema` defaults to what the types of `storage` say. Only columns that say too
      # little need it, such as times of day in an `Int64` array or UUIDs in a
      # `BinaryView` array.
      def initialize(@storage : StructArray, schema : ShreddingSchema? = nil)
        @schema = schema || ShreddingSchema.from_storage(@storage.data_type)
        @reader = ShreddedReader.new(@storage, @schema)
      end

      # Wraps `storage`, which stays with its owner: the column has a reference of its own,
      # and none is left if this raises. `schema` is as in `.new`.
      def self.over(storage : StructArray, schema : ShreddingSchema? = nil) : VariantColumn
        owned = storage.retain
        begin
          new(owned, schema)
        rescue ex
          owned.release
          raise ex
        end
      end

      # Builds an unshredded column from framed `VariantBlob`s, where `nil` is a null row.
      def self.from_blobs(blobs : Enumerable(Bytes?), pool : MemoryPool = MemoryPool.default) : VariantColumn
        blobs = blobs.to_a # counting an iterator would use it up
        build(ShreddingSchema.untyped, blobs.size, pool, false) do |builder|
          blobs.each { |blob| append(builder, blob.try { |bytes| VariantRef.from_blob(bytes) }) }
        end
      end

      # Builds an unshredded column from JSON documents, where `nil` is a null row.
      def self.from_json(documents : Enumerable(String?), pool : MemoryPool = MemoryPool.default) : VariantColumn
        documents = documents.to_a # counting an iterator would use it up
        build(ShreddingSchema.untyped, documents.size, pool, false) do |builder|
          documents.each do |document|
            append(builder, document.try { |json| VariantRef.new(*VariantEncoder.encode_json(json)) })
          end
        end
      end

      # Builds an unshredded column from `VariantRef`s, where `nil` is a null row.
      def self.from_refs(refs : Enumerable(VariantRef?), pool : MemoryPool = MemoryPool.default) : VariantColumn
        refs = refs.to_a # counting an iterator would use it up
        build(ShreddingSchema.untyped, refs.size, pool, false) do |builder|
          refs.each { |ref| append(builder, ref) }
        end
      end

      # Builds a column with the values and the shredded paths of a `VariantShredder` layout.
      def self.from_shredded(column : ShreddedVariantColumn, pool : MemoryPool = MemoryPool.default) : VariantColumn
        build(ShreddingSchema.from_specs(column.specs), column.length, pool, false) do |builder|
          column.length.times do |row|
            append(builder, column.reconstruct_blob(row).try { |bytes| VariantRef.from_blob(bytes) })
          end
        end
      end

      private def self.append(builder : ShreddedBuilder, ref : VariantRef?) : Nil
        ref ? builder.append(ref) : builder.append_null
      end

      protected def self.build(schema : ShreddingSchema, capacity : Int32, pool : MemoryPool, exact_types : Bool, & : ShreddedBuilder ->) : VariantColumn
        builder = ShreddedBuilder.new(schema, capacity, pool, exact_types)
        begin
          yield builder
          storage = builder.finish
          begin
            new(storage, schema)
          rescue ex
            storage.release
            raise ex
          end
        ensure
          builder.release
        end
      end

      # Returns the Arrow field of this column, tagged with the Variant extension type.
      def field(name : String, nullable : Bool = true) : Field
        Field.new(name, @storage.data_type, nullable, metadata: {
          "ARROW:extension:name"     => EXTENSION_NAME,
          "ARROW:extension:metadata" => "",
        })
      end

      # Returns `true` if `field` is tagged with the Variant extension type.
      def self.variant?(field : Field) : Bool
        field.metadata.try(&.["ARROW:extension:name"]?) == EXTENSION_NAME
      end

      # Number of rows.
      def length : Int32
        @storage.length
      end

      # :ditto:
      def size : Int32
        length
      end

      # Returns `true` if `row` is null, which is not the same as holding a Variant null.
      def null?(row : Int32) : Bool
        check_row(row)
        @storage.null?(row)
      end

      # Returns `true` if some of the values are in typed columns.
      def shredded? : Bool
        !@schema.type.untyped?
      end

      private def check_row(row : Int32) : Nil
        unless 0 <= row < length
          raise IndexOutOfBoundsError.new("Row #{row} out of bounds for VariantColumn length #{length}")
        end
      end

      # Returns the value of `row`, put together from its columns, or `nil` if it is null.
      #
      # Raises `VariantError` if the columns contradict each other.
      def [](row : Int32) : VariantRef?
        check_row(row)
        @reader.read(row).try { |ref| VariantRef.new(ref.metadata, ref.value.dup) }
      end

      # Yields every row in order.
      def each(& : VariantRef? ->) : Nil
        length.times { |row| yield self[row] }
      end

      # Yields every row in order without copying it. A yielded reference is only
      # valid during the block, so use `#each` to keep the values.
      def each_borrowed(& : VariantRef? ->) : Nil
        length.times { |row| yield @reader.read(row) }
      end

      # Returns the value of `row` as a framed `VariantBlob`, or `nil` if it is null.
      def blob(row : Int32) : Bytes?
        check_row(row)
        @reader.read(row).try { |ref| VariantBlob.pack(ref.metadata.bytes, ref.value) }
      end

      # Moves the parts of the values that `schema` names into typed columns.
      #
      # Whole numbers and decimals count as one type, as in the specification, so an
      # `int64` column takes integers of every width. With `exact_types`, only values
      # of exactly the type of the column are shredded, and `#unshred` returns the
      # same types as before.
      def shred(schema : ShreddingSchema, pool : MemoryPool = MemoryPool.default, exact_types : Bool = false) : VariantColumn
        VariantColumn.build(schema, length, pool, exact_types) do |builder|
          each_borrowed { |ref| ref ? builder.append(ref) : builder.append_null }
        end
      end

      # Shreds with the schema that `#infer_schema` returns.
      def shred(pool : MemoryPool = MemoryPool.default) : VariantColumn
        shred(infer_schema, pool)
      end

      # Moves everything back into the binary `value` column.
      def unshred(pool : MemoryPool = MemoryPool.default) : VariantColumn
        shred(ShreddingSchema.untyped, pool)
      end

      # Chooses a schema for these values: the most common type at each place that is
      # present in at least `min_presence` of its parents.
      def infer_schema(min_presence : Float64 = 0.5, max_columns : Int32 = 64, max_depth : Int32 = 8) : ShreddingSchema
        inference = SchemaInference.new(max_depth.clamp(0, ShreddingSchema::MAX_DEPTH - 1))
        each_borrowed { |ref| inference.add(ref) if ref }
        inference.schema(min_presence, max_columns)
      end

      # Returns the typed column of the object field at `path`, or of the values
      # themselves without a path. Returns `nil` if that place is not shredded.
      #
      # A null means that the value is missing, or that it has another type and is in
      # `#binary_value` or in the binary value of an enclosing object. The column stays
      # owned by this object.
      def typed_value(*path) : ColumnArray?
        group(*path).try { |found| ShreddedReader.child(found, "typed_value") }
      end

      # Returns the binary column with the values at `path` that are not in `#typed_value`.
      def binary_value(*path) : ColumnArray?
        group(*path).try { |found| ShreddedReader.child(found, "value") }
      end

      # Returns `true` if `#typed_value` holds every value at `path`, so that it can be
      # read, or its statistics be used, without looking at the binary column.
      def fully_typed?(*path) : Bool
        return false unless found = group(*path)
        return false unless ShreddedReader.child(found, "typed_value")
        binary = ShreddedReader.child(found, "value")
        binary.nil? || binary.null_count == binary.length
      end

      private def group(*path) : StructArray?
        found = @storage
        path.each do |name|
          fields = ShreddedReader.child(found, "typed_value").as?(StructArray)
          return nil unless fields
          child = ShreddedReader.child(fields, name).as?(StructArray)
          return nil unless child
          found = child
        end
        found
      end

      # Frees the arrays. Later calls do nothing.
      def release : Nil
        return if @released
        @released = true
        @storage.release
      end
    end
  end
end
