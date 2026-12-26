require "./spec_helper"

private alias V = Arrow::Variant
private alias Schema = Arrow::Variant::ShreddingSchema

# Builds the arrays that `spec/fixtures/shredded_variant.json` describes. The file
# holds the shredded_variant cases of apache/parquet-testing, read with pyarrow.
private class CaseBuilder
  def initialize(@pool : Arrow::MemoryPool)
  end

  def build(node : JSON::Any) : Arrow::ColumnArray
    case type = node["t"].as_s
    when "struct"
      children = node["children"].as_a.map { |child| build(child) }
      Arrow::StructArray.new(node["names"].as_a.map(&.as_s), children, validity: validity(node))
    when "list"
      offsets = node["offsets"].as_a.map(&.as_i)
      buffer = Arrow::AlignedBuffer.from_bytes(Slice.new(offsets.to_unsafe, offsets.size).to_unsafe_bytes, pool: @pool)
      Arrow::ListArray.new(buffer, build(node["child"]), offsets.size - 1, validity(node))
    when "string"
      Arrow::Utf8ViewArray.from_nullable(node["v"].as_a.map(&.as_s?), pool: @pool)
    when "binary"
      Arrow::BinaryViewArray.from_nullable(bytes(node), pool: @pool)
    when /^fixed_size_binary\[(\d+)\]$/
      Arrow::FixedSizeBinaryArray.from_nullable(bytes(node), $1.to_i, @pool)
    when "bool"   then Arrow::BooleanArray.from_nullable(node["v"].as_a.map(&.as_bool?), pool: @pool)
    when "int8"   then ints(node, Int8)
    when "int16"  then ints(node, Int16)
    when "int32"  then ints(node, Int32)
    when "int64"  then ints(node, Int64)
    when "uint32" then ints(node, UInt32)
    when "float"  then floats(node, Float32)
    when "double" then floats(node, Float64)
    when "date32[day]"
      typed(node, Int32, Arrow::DataType.date32)
    when "time64[us]"
      typed(node, Int64, Arrow::DataType.time64(Arrow::TimeUnit::Microsecond))
    when /^timestamp\[(us|ns)(, tz=UTC)?\]$/
      unit = $1 == "us" ? Arrow::TimeUnit::Microsecond : Arrow::TimeUnit::Nanosecond
      typed(node, Int64, Arrow::DataType.timestamp(unit, $2? ? "UTC" : nil))
    when /^decimal128\((\d+), (\d+)\)$/
      Arrow::Decimal128Array.from_nullable(node["v"].as_a.map(&.as_s?.try(&.to_i128)), $1.to_i, $2.to_i, pool: @pool)
    else
      raise "unexpected type #{type}"
    end
  end

  private def validity(node : JSON::Any) : Arrow::ValidityBitmap?
    valid = node["valid"].as_a.map(&.as_bool)
    valid.all? ? nil : Arrow::ValidityBitmap.from_bools(valid, pool: @pool)
  end

  private def bytes(node : JSON::Any) : Array(Bytes?)
    node["v"].as_a.map { |v| v.as_s?.try(&.hexbytes).as(Bytes?) }
  end

  private def ints(node : JSON::Any, type : T.class) : Arrow::ColumnArray forall T
    Arrow::PrimitiveArray(T).from_nullable(node["v"].as_a.map { |v| v.as_i64?.try { |n| T.new(n) } }, pool: @pool)
  end

  private def floats(node : JSON::Any, type : T.class) : Arrow::ColumnArray forall T
    values = node["v"].as_a.map { |v| v.as_s?.try { |hex| IO::ByteFormat::LittleEndian.decode(T, hex.hexbytes) } }
    Arrow::PrimitiveArray(T).from_nullable(values, pool: @pool)
  end

  private def typed(node : JSON::Any, type : T.class, data_type : Arrow::DataType) : Arrow::ColumnArray forall T
    builder = Arrow::PrimitiveArrayBuilder(T).new(16, pool: @pool, data_type: data_type)
    node["v"].as_a.each { |v| builder.append_nullable(v.as_i64?.try { |n| T.new(n) }) }
    builder.finish
  end
end

private def with_pool(& : Arrow::MemoryPool ->) : Nil
  pool = Arrow::MemoryPool.new
  yield pool
  pool.live_allocations.should eq(0)
end

private def shred(documents : Array(String?), schema : Schema, exact_types : Bool = false, & : V::VariantColumn ->) : Nil
  with_pool do |pool|
    column = V::VariantColumn.from_json(documents, pool: pool)
    begin
      shredded = column.shred(schema, pool: pool, exact_types: exact_types)
      begin
        yield shredded
      ensure
        shredded.release
      end
    ensure
      column.release
    end
  end
end

private def validity(array : Arrow::ColumnArray) : Array(Bool)
  Array.new(array.length) { |i| array.valid?(i) }
end

private def json(column : V::VariantColumn) : Array(String?)
  column.map { |ref| ref.try(&.to_json).as(String?) }
end

private def blobs(values : Array(V::VariantValue::Raw)) : Array(Bytes?)
  values.map { |value| V::VariantEncoder.encode_blob(value).as(Bytes?) }
end

# Reads a column whose values are all in `typed`, and takes ownership of that.
private def read_typed(typed : Arrow::ColumnArray, pool : Arrow::MemoryPool, schema : Schema? = nil, json : Bool = false) : Array(V::VariantValue::Raw)
  metadata = Arrow::BinaryViewArray.from_values(Array.new(typed.length, V::VariantMetadata::EMPTY_BYTES), pool: pool)
  storage = Arrow::StructArray.new(["metadata", "typed_value"], [metadata, typed] of Arrow::ColumnArray)
  begin
    V::VariantColumn.new(storage, schema).map do |ref|
      value = ref.not_nil!
      (json ? value.to_json : value.to_value.raw).as(V::VariantValue::Raw)
    end
  ensure
    storage.release
  end
end

# Builds integers of another `type`, such as a decimal.
private def typed_ints(width : T.class, type : Arrow::DataType, values : Array(T), pool : Arrow::MemoryPool) : Arrow::ColumnArray forall T
  builder = Arrow::PrimitiveArrayBuilder(T).new(values.size, pool: pool, data_type: type)
  values.each { |value| builder.append(value) }
  builder.finish
end

describe Arrow::Variant::VariantColumn do
  describe "the shredded_variant cases of parquet-testing" do
    cases = JSON.parse(File.read("#{__DIR__}/fixtures/shredded_variant.json")).as_a

    it "covers every case" do
      cases.size.should eq(137)
    end

    cases.each do |test_case|
      number = test_case["case"].as_i

      it "reads case #{number}, #{test_case["test"]}" do
        with_pool do |pool|
          builder = CaseBuilder.new(pool)
          storage = builder.build(test_case["array"]).as(Arrow::StructArray)
          begin
            if test_case["error"]?
              expect_raises(V::VariantError) do
                V::VariantColumn.new(storage).each(&.try(&.to_value))
              end
              next
            end

            column = V::VariantColumn.new(storage)
            expected = test_case["expected"].as_a.map(&.as_s?)
            column.length.should eq(expected.size)
            expected.each_with_index do |hex, row|
              ref = column[row]
              if hex
                bytes = hex.hexbytes
                # The files hold the metadata followed by the value.
                metadata = ref.not_nil!.metadata.bytes
                bytes[0, metadata.size].should eq(metadata)
                wanted = V::VariantRef.new(metadata, bytes + metadata.size)
                ref.not_nil!.to_value.should eq(wanted.to_value)
                ref.not_nil!.type.should eq(wanted.type)
              else
                ref.should be_nil
              end
            end

            # What was read shreds and comes back the same.
            again = column.shred(column.schema, pool: pool, exact_types: true)
            column.length.times { |row| again[row].try(&.to_value).should eq(column[row].try(&.to_value)) }
            again.release
          ensure
            storage.release
          end
        end
      end
    end
  end

  describe "#shred" do
    it "splits objects into typed fields and the rest" do
      schema = Schema.object({"id" => Schema.int64, "name" => Schema.string})
      documents = [%({"id":1,"name":"a"}), %({"extra":true,"id":2}), %({"id":"x","name":null}), nil, "5", "{}"] of String?
      shred(documents, schema) do |column|
        column.schema.should eq(schema)
        column.storage.data_type.should eq(schema.storage_type)
        json(column).should eq(documents)
        column.typed_value("id").as(Arrow::Int64Array).to_a.should eq([1, 2, nil, nil, nil, nil])
        column.typed_value("name").as(Arrow::Utf8ViewArray).to_a.should eq(["a", nil, nil, nil, nil, nil])
        # The type mismatch and the Variant null stay in the fields' own value columns.
        column.binary_value("id").as(Arrow::BinaryViewArray).to_a.should eq([nil, nil, Bytes[5, 'x'.ord], nil, nil, nil])
        column.binary_value("name").as(Arrow::BinaryViewArray).to_a.should eq([nil, nil, Bytes[0], nil, nil, nil])
        # Only what no typed column takes is in the main value column.
        column.binary_value.as(Arrow::BinaryViewArray).to_a.map(&.nil?).should eq([true, false, true, true, false, true])
        validity(column.typed_value.not_nil!).should eq([true, true, true, false, false, true])
        column.null?(3).should be_true
        column.fully_typed?("id").should be_false
        column.typed_value("other").should be_nil
        column.typed_value("id", "deeper").should be_nil
      end
    end

    it "nests objects and arrays" do
      schema = Schema.object({
        "user" => Schema.object({"id" => Schema.int64, "tags" => Schema.array(Schema.string)}),
        "path" => Schema.array(Schema.object({"x" => Schema.float64})),
      })
      documents = [
        %({"path":[{"x":1.5},{"x":2.5,"y":3},7,null,{}],"user":{"id":1,"tags":["a","b"]}}),
        %({"path":[],"user":{"id":1.25,"more":[1,2],"tags":["a",1,[2]]}}),
        %({"path":{"x":1},"user":[1]}),
        %({"user":{}}),
      ] of String?
      shred(documents, schema) do |column|
        json(column).should eq(documents)
        column.typed_value("user", "id").as(Arrow::Int64Array).to_a.should eq([1, nil, nil, nil])
        tags = column.typed_value("user", "tags").as(Arrow::ListArray)
        validity(tags).should eq([true, true, false, false])
        tags.values.as(Arrow::StructArray).child("typed_value").as(Arrow::Utf8ViewArray).to_a.should eq(["a", "b", "a", nil, nil])
        # A missing element cannot be told from a null one, so nulls are written out.
        elements = column.typed_value("path").as(Arrow::ListArray).values.as(Arrow::StructArray)
        elements.child("value").as(Arrow::BinaryViewArray)[3].should eq(Bytes[0])
      end
    end

    it "keeps every type exactly with exact_types" do
      time = V::VariantTime.new(45_234_123_456)
      uuid = UUID.new("f24f9b64-81fa-49d1-b74e-8c09a6e31c56")
      values = [
        nil, true, false, 1_i8, 300_i16, 70_000_i32, 5_000_000_000, 1.5_f32, 2.5, "text", "x" * 70, "bin".to_slice,
        V::VariantDate.new(-3), time, uuid, V::VariantTimestamp.new(-1), V::VariantTimestampNTZ.new(2),
        V::VariantTimestampNanos.new(-3), V::VariantTimestampNTZNanos.new(4), V::VariantDecimal.new(12345, 2),
        V::VariantDecimal.new(-12_345_678_901, 3), V::VariantDecimal.new(10_i128 ** 30, 3),
        [V::VariantValue.new("a"), V::VariantValue.new(1_i8)], {"a" => V::VariantValue.new(1_i8)},
      ] of V::VariantValue::Raw
      schemas = {
        Schema.boolean => 2, Schema.int8 => 1, Schema.int16 => 1, Schema.int32 => 1, Schema.int64 => 1,
        Schema.float32 => 1, Schema.float64 => 1, Schema.string => 2, Schema.binary => 1, Schema.date => 1,
        Schema.time => 1, Schema.uuid => 1, Schema.timestamp => 1, Schema.timestamp_ntz => 1,
        Schema.timestamp_nanos => 1, Schema.timestamp_ntz_nanos => 1, Schema.decimal(9, 2) => 1,
        Schema.decimal(18, 3) => 1, Schema.decimal(38, 3) => 1, Schema.array(Schema.int8) => 1,
        Schema.object({"a" => Schema.int8}) => 1, Schema.untyped => 0,
      }
      with_pool do |pool|
        column = V::VariantColumn.from_blobs(blobs(values), pool: pool)
        schemas.each do |schema, count|
          shredded = column.shred(schema, pool: pool, exact_types: true)
          shredded.map(&.not_nil!.to_value.raw).should eq(values)
          shredded.map(&.not_nil!.type).should eq(column.map(&.not_nil!.type))
          typed = shredded.typed_value
          (typed ? typed.length - typed.null_count : 0).should eq(count)
          shredded.release
        end
        column.release
      end
    end

    it "treats whole numbers and decimals as one type" do
      values = [1_i8, 70_000_i32, V::VariantDecimal.new(500, 2), V::VariantDecimal.new(125, 2), 5_000_000_000, 1.0] of V::VariantValue::Raw
      with_pool do |pool|
        column = V::VariantColumn.from_blobs(blobs(values), pool: pool)
        ints = column.shred(Schema.int32, pool: pool)
        ints.typed_value.as(Arrow::Int32Array).to_a.should eq([1, 70_000, 5, nil, nil, nil])
        json(ints).should eq(["1", "70000", "5", "1.25", "5000000000", "1.0"])
        ints.release
        decimals = column.shred(Schema.decimal(9, 1), pool: pool)
        decimals.typed_value.as(Arrow::Decimal128Array).to_a.should eq([10, 700_000, 50, nil, nil, nil])
        decimals.map(&.not_nil!.as_f64).should eq([1.0, 70_000.0, 5.0, 1.25, 5e9, 1.0])
        decimals.release
        column.release
      end
    end

    it "keeps strings that are not UTF-8 out of the string column" do
      value = Bytes[(2 << 2) | 1, 0xff, 0xfe]
      with_pool do |pool|
        column = V::VariantColumn.from_refs([V::VariantRef.new(V::VariantMetadata::EMPTY_BYTES, value)] of V::VariantRef?, pool: pool)
        shredded = column.shred(Schema.string, pool: pool)
        shredded.typed_value.not_nil!.null_count.should eq(1)
        shredded[0].not_nil!.value.should eq(value)
        shredded.release
        column.release
      end
    end

    it "follows metadata that changes from row to row or is not sorted" do
      unsorted = V::VariantMetadata.build(["z", "b", "a"], sorted: false)
      value = V::VariantEncoder.encode_with_metadata(
        V::VariantValue.new({"a" => V::VariantValue.new(1_i8), "b" => V::VariantValue.new(2_i8), "z" => V::VariantValue.new(3_i8)}), unsorted)
      rows = [
        V::VariantRef.new(unsorted, value),
        V::VariantRef.from_blob(V::VariantEncoder.encode_json_blob(%({"a":4,"b":5}))),
        V::VariantRef.from_blob(V::VariantEncoder.encode_json_blob(%({"b":6,"c":7}))),
      ] of V::VariantRef?
      with_pool do |pool|
        column = V::VariantColumn.from_refs(rows, pool: pool)
        shredded = column.shred(Schema.object({"z" => Schema.int8, "b" => Schema.int8}), pool: pool)
        json(shredded).should eq([%({"a":1,"b":2,"z":3}), %({"a":4,"b":5}), %({"b":6,"c":7})])
        shredded[0].not_nil!.get("z").try(&.as_i64).should eq(3)
        shredded.typed_value("b").as(Arrow::Int8Array).to_a.should eq([2, 5, 6])
        shredded.release
        column.release
      end
    end

    it "handles objects and arrays with more than 255 members" do
      object = "{" + (0...400).map { |i| %("k%03d":%d) % {i, i} }.join(',') + "}"
      array = "[" + (0...70_000).join(',') + "]"
      schema = Schema.object({"k001" => Schema.int64, "k399" => Schema.int64})
      shred([object] of String?, schema) { |column| json(column).should eq([object]) }
      shred([array] of String?, Schema.array(Schema.int32)) { |column| json(column).should eq([array]) }
    end

    it "gives out rows that stay valid" do
      shred([%({"id":1}), %({"id":2}), nil] of String?, Schema.object({"id" => Schema.int64})) do |column|
        column.to_a.map(&.try(&.to_json)).should eq([%({"id":1}), %({"id":2}), nil])
        borrowed = [] of String?
        column.each_borrowed { |ref| borrowed << ref.try(&.to_json) }
        borrowed.should eq([%({"id":1}), %({"id":2}), nil])
      end
    end

    it "frees everything when memory runs out" do
      schema = Schema.object({"id" => Schema.int64, "tags" => Schema.array(Schema.object({"n" => Schema.string}))})
      column = V::VariantColumn.from_json(Array(String?).new(200) { |i| %({"id":#{i},"tags":[{"n":"a longer string #{i}"}],"x":#{i}}) })
      outcomes = Set(Bool).new
      (1..150).each do |step|
        pool = Arrow::MemoryPool.new(limit_bytes: step * 2048_i64)
        begin
          column.shred(schema, pool: pool).release
          outcomes << true
        rescue Arrow::MemoryLimitError
          outcomes << false
        end
        {step, pool.live_allocations}.should eq({step, 0})
      end
      outcomes.size.should eq(2)
      column.release
    end

    it "unshreds" do
      schema = Schema.object({"id" => Schema.int64})
      documents = [%({"id":1,"x":2}), nil, %("s")] of String?
      shred(documents, schema) do |column|
        plain = column.unshred
        plain.shredded?.should be_false
        plain.storage.field_names.should eq(["metadata", "value"])
        json(plain).should eq(documents)
        plain.release
      end
    end

    it "slices" do
      schema = Schema.object({"id" => Schema.array(Schema.int64)})
      documents = (0...20).map { |i| %({"id":[#{i},#{i + 1}],"x":#{i}}).as(String?) }
      shred(documents, schema) do |column|
        part = V::VariantColumn.new(column.storage.slice(7, 9))
        json(part).should eq(documents[7, 9])
        part.release
      end
    end
  end

  describe "#infer_schema" do
    it "chooses the most common type of each place" do
      documents = [
        %({"id":1,"score":1.5,"tags":["a"],"user":{"name":"x"},"rare":1,"mixed":1}),
        %({"id":2,"score":2.5,"tags":["b","c"],"user":{"name":"y"},"mixed":"s"}),
        %({"id":3,"score":3.5,"tags":[],"user":{"name":null},"mixed":true}),
        nil,
      ] of String?
      column = V::VariantColumn.from_json(documents)
      begin
        column.infer_schema.to_s.should eq("OBJECT<id: INT64, score: FLOAT64, tags: ARRAY<STRING>, user: OBJECT<name: STRING>>")
        column.infer_schema(min_presence: 0.3).to_s.should contain("rare: INT64")
        column.infer_schema(max_columns: 1).to_s.should eq("OBJECT<id: INT64>")
        column.infer_schema(max_depth: 1).to_s.should eq("OBJECT<id: INT64, score: FLOAT64>")
        shredded = column.shred
        shredded.fully_typed?("id").should be_true
        shredded.fully_typed?("user", "name").should be_false
        shredded.map(&.try { |ref| JSON.parse(ref.to_json) }).should eq(documents.map(&.try { |document| JSON.parse(document) }))
        shredded.release
      ensure
        column.release
      end
    end

    it "makes decimals wide enough for all of them" do
      values = [V::VariantDecimal.new(12345, 2), V::VariantDecimal.new(1, 6), 1_000_000_i32] of V::VariantValue::Raw
      column = V::VariantColumn.from_blobs(blobs(values))
      column.infer_schema.should eq(Schema.decimal(18, 6))
      shredded = column.shred
      shredded.fully_typed?.should be_true
      shredded.release
      column.release
    end

    it "shreds nothing without a common type" do
      column = V::VariantColumn.from_json(["1", %("a"), "{}", "[]", "null"] of String?)
      column.infer_schema.should eq(Schema.untyped)
      column.release
      empty = V::VariantColumn.from_json([] of String?)
      empty.infer_schema.should eq(Schema.untyped)
      empty.shred.length.should eq(0)
      empty.release
    end
  end

  it "builds columns from iterators, which yield their values only once" do
    documents = [%({"a":1}), nil, %("x")] of String?
    from_json = V::VariantColumn.from_json(documents.each)
    from_blobs = V::VariantColumn.from_blobs(Array(Bytes?).new(3) { |i| from_json.blob(i) }.each)
    from_refs = V::VariantColumn.from_refs(from_json.to_a.each)
    {from_json, from_blobs, from_refs}.each do |column|
      column.map(&.try(&.to_json)).should eq(documents)
      column.release
    end
  end

  describe "storage types" do
    it "says what every type is stored as" do
      utc = Arrow::DataType.timestamp(Arrow::TimeUnit::Microsecond, "UTC")
      types = {
        Schema.boolean => Arrow::DataType.boolean, Schema.int8 => Arrow::DataType.int8, Schema.int16 => Arrow::DataType.int16,
        Schema.int32 => Arrow::DataType.int32, Schema.int64 => Arrow::DataType.int64, Schema.float32 => Arrow::DataType.float32,
        Schema.float64 => Arrow::DataType.float64, Schema.decimal(9, 2) => Arrow::DataType.decimal128(9, 2),
        Schema.date => Arrow::DataType.date32, Schema.time => Arrow::DataType.time64(Arrow::TimeUnit::Microsecond),
        Schema.timestamp => utc, Schema.timestamp_ntz => Arrow::DataType.timestamp(Arrow::TimeUnit::Microsecond),
        Schema.timestamp_nanos => Arrow::DataType.timestamp(Arrow::TimeUnit::Nanosecond, "UTC"),
        Schema.timestamp_ntz_nanos => Arrow::DataType.timestamp(Arrow::TimeUnit::Nanosecond),
        Schema.binary => Arrow::DataType.binary_view, Schema.string => Arrow::DataType.utf8_view,
        Schema.uuid => Arrow::DataType.fixed_size_binary(16),
      }
      # Every scalar type, that is all but untyped, arrays and objects.
      types.size.should eq(V::ShreddedType.values.count(&.scalar?))
      with_pool do |pool|
        column = V::VariantColumn.from_json([nil, "null"] of String?, pool: pool)
        types.each do |schema, type|
          schema.typed_value_type.should eq(type)
          Schema.from_data_type(type).should eq(schema)
          Schema.from_storage(schema.storage_type).should eq(schema)
          shredded = column.shred(schema, pool: pool)
          shredded.typed_value.not_nil!.data_type.should eq(type)
          shredded.storage.validate!(values: true)
          V::VariantColumn.new(shredded.storage).schema.should eq(schema)
          shredded.release
        end
        column.release
      end
    end

    it "marks the parts that the specification requires, and UUIDs" do
      schema = Schema.object({"ids" => Schema.array(Schema.uuid), "at" => Schema.time})
      documents = [%({"ids":[null,1],"at":2}), "5", nil] of String?
      shred(documents, schema) do |column|
        column.storage.validate!(values: true)
        fields = column.storage.data_type.child_fields.not_nil!
        fields.map { |field| {field.name, field.nullable?} }.should eq([{"metadata", false}, {"value", true}, {"typed_value", true}])
        members = fields[2].data_type.child_fields.not_nil!
        members.map { |field| {field.name, field.nullable?} }.should eq([{"ids", false}, {"at", false}])
        element = members[0].data_type.child_field(1).data_type.child_field
        {element.name, element.nullable?}.should eq({"element", false})
        element.data_type.child_field(1).metadata.should eq(Schema::UUID_METADATA)
        json(column).should eq([%({"at":2,"ids":[null,1]}), "5", nil])
      end
    end

    it "reads the other arrays that hold a type" do
      with_pool do |pool|
        times = Arrow::Int64Array.from_values([1_i64, 2_i64], pool: pool)
        read_typed(times, pool, Schema.time).should eq([V::VariantTime.new(1), V::VariantTime.new(2)])
        id = UUID.new("f24f9b64-81fa-49d1-b74e-8c09a6e31c56")
        read_typed(Arrow::BinaryViewArray.from_values([id.bytes.to_slice], pool: pool), pool, Schema.uuid).should eq([id])
        halves = Arrow::Float16Array.from_values([Arrow::Float16.new(1.5_f32)], pool: pool)
        read_typed(halves, pool, Schema.float32).should eq([1.5_f32])
        small = typed_ints(Int32, Arrow::DataType.decimal32(5, 2), [123, -45], pool)
        read_typed(small, pool).should eq([V::VariantDecimal.new(123, 2), V::VariantDecimal.new(-45, 2)])
        medium = typed_ints(Int64, Arrow::DataType.decimal64(18, 0), [5_i64], pool)
        read_typed(medium, pool).should eq([V::VariantDecimal.new(5, 0)])
        runs = Arrow::RunEndEncodedArray.new(Arrow::Int32Array.from_values([2, 3], pool: pool),
          Arrow::Utf8ViewArray.from_nullable(["a", nil], pool: pool), 3)
        read_typed(runs, pool).should eq(["a", "a", nil])
      end
    end

    it "reads elements from list views and fixed-size lists" do
      with_pool do |pool|
        numbers = -> { Arrow::StructArray.new(["typed_value"], [Arrow::Int8Array.from_values([1_i8, 2_i8, 3_i8, 4_i8], pool: pool)] of Arrow::ColumnArray) }
        type = numbers.call.tap(&.release).data_type
        fixed = Arrow::FixedSizeListArray.new(numbers.call, 2, 2, data_type: Arrow::DataType.fixed_size_list(type, 2))
        read_typed(fixed, pool, json: true).should eq(["[1,2]", "[3,4]"])
        buffers = [[2, 0], [2, 1]].map { |ints| Arrow::AlignedBuffer.from_bytes(Slice.new(ints.to_unsafe, 2).to_unsafe_bytes, pool: pool) }
        views = Arrow::ListViewArray.new(buffers[0], buffers[1], numbers.call, 2)
        read_typed(views, pool, json: true).should eq(["[3,4]", "[1]"])
      end
    end

    it "takes the closest type for those that Variant lacks" do
      {
        Arrow::DataType.float16 => Schema.float32, Arrow::DataType.date64 => Schema.date, Arrow::DataType.time32 => Schema.time,
        Arrow::DataType.time64 => Schema.time, Arrow::DataType.fixed_size_binary(4) => Schema.binary,
        Arrow::DataType.decimal32(5, 2) => Schema.decimal(5, 2), Arrow::DataType.decimal64(12, 2) => Schema.decimal(12, 2),
        Arrow::DataType.decimal256(20, 2) => Schema.decimal(20, 2),
        Arrow::DataType.fixed_size_list(Arrow::DataType.int8, 3) => Schema.array(Schema.int8),
        Arrow::DataType.list_view(Arrow::DataType.int8) => Schema.array(Schema.int8),
      }.each { |type, schema| Schema.from_data_type(type).should eq(schema) }
      expect_raises(V::VariantError, "Unsupported") { Schema.from_data_type(Arrow::DataType.decimal256(39, 2)) }
      expect_raises(V::VariantError, "Invalid shredded decimal") { Schema.from_data_type(Arrow::DataType.decimal128(5, -2)) }
      V::VariantValue.new(Arrow::Float16.new(0.5_f32)).raw.should eq(0.5_f32)
    end

    it "refuses arrays of another type instead of misreading them" do
      with_pool do |pool|
        money = typed_ints(Int64, Arrow::DataType.decimal64(18, 2), [5_i64], pool)
        [Schema.int64, Schema.time, Schema.timestamp, Schema.decimal(18, 3)].each do |schema|
          expect_raises(V::VariantError, "cannot be read") { read_typed(money.retain, pool, schema) }
        end
        money.release
        millis = typed_ints(Int64, Arrow::DataType.timestamp(Arrow::TimeUnit::Millisecond, "UTC"), [5_i64], pool)
        expect_raises(V::VariantError, "Unsupported") { read_typed(millis.retain, pool) }
        expect_raises(V::VariantError, "cannot be read") { read_typed(millis, pool, Schema.timestamp) }
        local = typed_ints(Int64, Arrow::DataType.timestamp(Arrow::TimeUnit::Microsecond), [5_i64], pool)
        expect_raises(V::VariantError, "cannot be read") { read_typed(local, pool, Schema.timestamp) }
        short = Arrow::FixedSizeBinaryArray.from_values(["four".to_slice], 4, pool)
        expect_raises(V::VariantError, "Unsupported") { read_typed(short.retain, pool) }
        expect_raises(V::VariantError, "cannot be read") { read_typed(short, pool, Schema.uuid) }
        late = typed_ints(Int64, Arrow::DataType.time64(Arrow::TimeUnit::Microsecond), [86_400_000_000], pool)
        expect_raises(V::VariantError, "outside one day") { read_typed(late, pool) }
      end
    end
  end

  it "adds shredded field names that the metadata lacks" do
    with_pool do |pool|
      metadata = V::VariantMetadata.build(["b"])
      value = V::VariantEncoder.encode_with_metadata(V::VariantValue.new({"b" => V::VariantValue.new(1_i8)}), metadata)
      group = Arrow::StructArray.new(["typed_value"], [Arrow::Int64Array.from_values([7_i64, 8_i64], pool: pool)] of Arrow::ColumnArray)
      storage = Arrow::StructArray.new(["metadata", "value", "typed_value"], [
        Arrow::BinaryViewArray.from_values([metadata.bytes, metadata.bytes], pool: pool),
        Arrow::BinaryViewArray.from_nullable([value, nil], pool: pool),
        Arrow::StructArray.new(["a"], [group] of Arrow::ColumnArray),
      ] of Arrow::ColumnArray)
      column = V::VariantColumn.new(storage)
      json(column).should eq([%({"a":7,"b":1}), %({"a":8})])
      column[0].not_nil!.get("a").try(&.as_i64).should eq(7)
      column.release
    end
  end

  it "reads dictionary encoded and constant columns" do
    with_pool do |pool|
      metadata = Arrow::ConstantArray.new(Arrow::BinaryViewArray.from_values([V::VariantMetadata::EMPTY_BYTES], pool: pool), 3)
      keys = Arrow::Int32Array.from_nullable([1, nil, 0] of Int32?, pool: pool)
      words = Arrow::DictionaryArray.new(keys, Arrow::Utf8ViewArray.from_values(["a", "b"], pool: pool))
      column = V::VariantColumn.new(Arrow::StructArray.new(["metadata", "typed_value"], [metadata, words] of Arrow::ColumnArray))
      column.schema.should eq(Schema.string)
      json(column).should eq([%("b"), "null", %("a")])
      column.release
    end
  end

  it "takes over the values and paths of a VariantShredder layout" do
    documents = [%({"id":1,"u":{"n":"a"}}), %({"id":"x"}), nil, "[1]"] of String?
    specs = [V::ShreddedFieldSpec.new("id", Arrow::DataType.int64), V::ShreddedFieldSpec.new("u.n", Arrow::DataType.utf8_view)]
    old = V::VariantShredder.shred(documents.map { |json| json.try { |text| V::VariantEncoder.encode_json_blob(text) }.as(Bytes?) }, specs)
    column = V::VariantColumn.from_shredded(old)
    old.release
    column.schema.to_s.should eq("OBJECT<id: INT64, u: OBJECT<n: STRING>>")
    json(column).should eq(documents)
    column.typed_value("u", "n").as(Arrow::Utf8ViewArray).to_a.should eq(["a", nil, nil, nil])
    column.release

    expect_raises(V::VariantError, "both a value and an object") do
      Schema.from_specs([V::ShreddedFieldSpec.new("u", Arrow::DataType.int64), V::ShreddedFieldSpec.new("u.n", Arrow::DataType.int64)])
    end
  end

  it "tags its field with the Variant extension type" do
    column = V::VariantColumn.from_json(["1"] of String?)
    field = column.field("v")
    field.data_type.should eq(column.storage.data_type)
    V::VariantColumn.variant?(field).should be_true
    V::VariantColumn.variant?(Arrow::Field.new("v", Arrow::DataType.int64)).should be_false
    column.release
  end

  describe "corrupt input" do
    it "rejects objects with a duplicate field" do
      metadata = V::VariantMetadata.build(["a"])
      ref = V::VariantRef.new(metadata, Bytes[0x02, 2, 0, 0, 0, 1, 2, 0, 0])
      with_pool do |pool|
        column = V::VariantColumn.from_refs([ref] of V::VariantRef?, pool: pool)
        expect_raises(V::VariantError, "duplicate field") { column.shred(Schema.object({"a" => Schema.int8}), pool: pool) }
        column.release
      end
    end

    it "rejects elements that share their bytes" do
      # 60 elements that all start at the same 63-byte string.
      io = IO::Memory.new
      io.write(Bytes[0x03, 60])
      60.times { io.write_byte(0) }
      io.write_byte(64)
      io.write_byte((63_u8 << 2) | 1)
      io.write(("x" * 63).to_slice)
      value = io.to_slice
      60.times { |i| value[2 + i] = (i.even? ? 0 : 64).to_u8 }
      with_pool do |pool|
        ref = V::VariantRef.new(V::VariantMetadata::EMPTY_BYTES, value)
        column = V::VariantColumn.from_refs([ref] of V::VariantRef?, pool: pool)
        expect_raises(V::VariantError) { column.shred(Schema.array(Schema.string), pool: pool) }
        column.release
      end
    end

    it "rejects storage that is not a Variant" do
      with_pool do |pool|
        ints = Arrow::Int64Array.from_values([1_i64], pool: pool)
        storage = Arrow::StructArray.new(["value"], [ints] of Arrow::ColumnArray)
        expect_raises(V::VariantError, "without metadata") { V::VariantColumn.new(storage) }
        storage.release
        expect_raises(V::VariantError, "Unsupported shredded value type") { Schema.from_data_type(Arrow::DataType.uint32) }
        expect_raises(V::VariantError, "Unsupported shredded value type") do
          Schema.from_data_type(Arrow::DataType.timestamp(Arrow::TimeUnit::Millisecond))
        end
      end
    end

    # The rule of all array constructors: what they refuse stays with the caller.
    it "takes ownership of storage only if it accepts it" do
      with_pool do |pool|
        ints = Arrow::Int64Array.from_values([1_i64], pool: pool)
        refused = Arrow::StructArray.new(["value"], [ints] of Arrow::ColumnArray)
        expect_raises(V::VariantError, "without metadata") { V::VariantColumn.new(refused) }
        refused.child(0).as(Arrow::Int64Array).to_a.should eq([1])
        expect_raises(V::VariantError, "without metadata") { V::VariantColumn.over(refused) }
        refused.release

        source = V::VariantColumn.from_json([%({"a":1})] of String?, pool: pool)
        column = V::VariantColumn.over(source.storage)
        source.release
        json(column).should eq([%({"a":1})])
        column.release
      end
    end

    it "limits the depth of a schema" do
      type = Arrow::DataType.int64
      (Schema::MAX_DEPTH + 1).times { type = Arrow::DataType.list(type) }
      expect_raises(V::VariantError, "nested deeper") { Schema.from_data_type(type) }
    end
  end
end
