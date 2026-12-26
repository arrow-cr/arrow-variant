require "./spec_helper"

private alias V = Arrow::Variant

private EMPTY_METADATA = Bytes[0x11, 0x00, 0x00]

private def value_ref(*bytes : Int32) : V::VariantRef
  V::VariantRef.new(EMPTY_METADATA, Bytes.new(bytes.size) { |i| bytes[i].to_u8 })
end

private def shred_json(docs : Array(String), specs : Array(V::ShreddedFieldSpec)? = nil, & : V::ShreddedVariantColumn ->) : Nil
  pool = Arrow::MemoryPool.new
  blobs = docs.map { |doc| V::VariantEncoder.encode_json_blob(doc).as(Bytes?) }
  column = specs ? V::VariantShredder.shred(blobs, specs, pool: pool) : V::VariantShredder.shred(blobs, pool: pool)
  begin
    yield column
  ensure
    column.release
  end
  pool.live_allocations.should eq(0)
end

# `depth` single-element arrays around a null, using 4-byte offsets.
private def nested_arrays(depth : Int32) : Bytes
  io = IO::Memory.new
  depth.times do |i|
    io.write_byte(0x0f_u8)
    io.write_byte(1_u8)
    io.write_bytes(0_u32, IO::ByteFormat::LittleEndian)
    io.write_bytes(((depth - i - 1) * 10 + 1).to_u32, IO::ByteFormat::LittleEndian)
  end
  io.write_byte(0_u8)
  io.to_slice
end

describe "Arrow::Variant robustness" do
  describe "corrupt input" do
    it "rejects lengths and counts beyond Int32 with VariantError" do
      # Binary and string primitives of 0xffffffff bytes.
      expect_raises(V::VariantError) { value_ref(15 << 2, 0xff, 0xff, 0xff, 0xff, 0).to_value }
      expect_raises(V::VariantError) { value_ref(16 << 2, 0xff, 0xff, 0xff, 0xff, 0).as_str }
      # Large array and object counts of 0xffffffff.
      expect_raises(V::VariantError) { value_ref(0x13, 0xff, 0xff, 0xff, 0xff, 0).size }
      expect_raises(V::VariantError) { value_ref(0x42, 0xff, 0xff, 0xff, 0xff, 0).to_json }
      # Metadata dictionary size of 0xffffffff.
      expect_raises(V::VariantError) { V::VariantMetadata.new(Bytes[0xd1, 0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0]) }
    end

    it "rejects a truncated Float32" do
      expect_raises(V::VariantError) { value_ref(14 << 2, 0, 0).to_value }
      # An array whose only element is a float that ends too early, followed by other bytes.
      expect_raises(V::VariantError) { value_ref(0x03, 1, 0, 2, 14 << 2, 0, 0, 0, 0).to_value }
    end

    it "rejects a value nested too deeply instead of overflowing the stack" do
      ref = V::VariantRef.new(EMPTY_METADATA, nested_arrays(100_000))
      expect_raises(V::VariantError) { ref.to_json }
      expect_raises(V::VariantError) { ref.to_value }
      V::VariantRef.new(EMPTY_METADATA, nested_arrays(500)).to_json.should eq("[" * 500 + "null" + "]" * 500)
    end

    it "rejects object fields that share bytes instead of expanding them exponentially" do
      metadata = V::VariantMetadata.build(["a", "b"]).bytes
      value = Bytes[0x00]
      35.times do
        io = IO::Memory.new
        io.write(Bytes[0x02, 2, 0, 1, 0, 0, value.size.to_u8])
        io.write(value)
        value = io.to_slice
      end
      ref = V::VariantRef.new(metadata, value)
      expect_raises(V::VariantError) { ref.to_json }
      expect_raises(V::VariantError) { ref.to_value }
    end
  end

  describe "decimals" do
    it "chooses the decimal width from the precision" do
      {
        {999_999_999_i128, V::PrimitiveType::Decimal4},
        {-999_999_999_i128, V::PrimitiveType::Decimal4},
        {1_000_000_000_i128, V::PrimitiveType::Decimal8},
        {999_999_999_999_999_999_i128, V::PrimitiveType::Decimal8},
        {1_000_000_000_000_000_000_i128, V::PrimitiveType::Decimal16},
      }.each do |unscaled, type|
        ref = V::VariantRef.new(*V::VariantEncoder.encode(V::VariantDecimal.new(unscaled, 2_u8)))
        ref.header_byte.should eq(type.value.to_u8 << 2)
        ref.as_decimal.not_nil!.unscaled.should eq(unscaled)
      end
    end

    it "rejects more than 38 digits and scales above 38" do
      expect_raises(V::VariantError) { V::VariantEncoder.encode(V::VariantDecimal.new(10_i128 ** 38, 0_u8)) }
      expect_raises(V::VariantError) { value_ref(8 << 2, 39, 1, 0, 0, 0).to_json }
    end

    it "prints the smallest Int128" do
      V::VariantDecimal.new(Int128::MIN, 0_u8).to_s.should eq(Int128::MIN.to_s)
    end
  end

  describe "temporal and UUID primitives" do
    it "round-trips time, nanosecond timestamps, and UUID" do
      uuid = UUID.new("00112233-4455-6677-8899-aabbccddeeff")
      time = V::VariantRef.new(*V::VariantEncoder.encode(V::VariantTime.new(45_296_000_001_i64)))
      time.header_byte.should eq(17_u8 << 2)
      time.as_time_of_day.not_nil!.micros.should eq(45_296_000_001_i64)
      time.to_json.should eq(%("12:34:56.000001"))

      nanos = V::VariantRef.new(*V::VariantEncoder.encode(V::VariantTimestampNanos.new(-1_i64)))
      nanos.header_byte.should eq(18_u8 << 2)
      nanos.as_timestamp_ns.should eq(-1_i64)
      nanos.to_json.should contain("1969-12-31T23:59:59.999999999")

      local = V::VariantRef.new(*V::VariantEncoder.encode(V::VariantTimestampNTZNanos.new(1_i64)))
      local.header_byte.should eq(19_u8 << 2)
      local.as_timestamp_ns.should eq(1_i64)

      id = V::VariantRef.new(*V::VariantEncoder.encode(uuid))
      id.header_byte.should eq(20_u8 << 2)
      id.value[1, 16].should eq(uuid.bytes.to_slice)
      id.as_uuid.should eq(uuid)
      id.to_json.should eq(%("00112233-4455-6677-8899-aabbccddeeff"))
    end

    it "raises VariantError for dates and timestamps outside the printable range" do
      expect_raises(V::VariantError) { V::VariantRef.new(*V::VariantEncoder.encode(V::VariantDate.new(Int32::MAX))).to_json }
      expect_raises(V::VariantError) { V::VariantRef.new(*V::VariantEncoder.encode(V::VariantTimestamp.new(Int64::MIN))).to_json }
    end
  end

  describe "JSON numbers and escapes" do
    it "keeps integers beyond Int64 exact and rejects numbers no type can hold" do
      ref = V::VariantRef.new(*V::VariantEncoder.encode_json("[9223372036854775808,-99999999999999999999999999999999999999]"))
      ref.get_index(0).not_nil!.type.should eq(V::VariantType::Decimal)
      ref.to_json.should eq("[9223372036854775808,-99999999999999999999999999999999999999]")
      expect_raises(V::VariantError) { V::VariantEncoder.encode_json("1e400") }
    end

    it "rejects an unpaired low surrogate" do
      expect_raises(JSON::ParseException) { V::VariantEncoder.encode_json(%("\\udc00")) }
      V::VariantRef.new(*V::VariantEncoder.encode_json(%("\\ud83d\\ude00"))).as_str.should eq("😀")
    end
  end

  describe "shredding" do
    it "keeps keys containing dots or empty keys apart from nested paths" do
      docs = [%({"":7,"a":{"b":1},"a.b":2}), %({"":8,"a":{"b":3},"a.b":4})]
      shred_json(docs) do |column|
        docs.each_with_index { |doc, i| JSON.parse(column.reconstruct_json(i).not_nil!).should eq(JSON.parse(doc)) }
      end
    end

    it "keeps keys that look like JSONPath syntax" do
      docs = [%({"$id":1," n":2,"n":3}), %({"$id":4," n":5,"n":6})]
      shred_json(docs) do |column|
        docs.each_with_index { |doc, i| JSON.parse(column.reconstruct_json(i).not_nil!).should eq(JSON.parse(doc)) }
      end
    end

    it "rejects duplicate field paths without leaking" do
      pool = Arrow::MemoryPool.new
      specs = [V::ShreddedFieldSpec.new("a", Arrow::DataType.int64), V::ShreddedFieldSpec.new("$.a", Arrow::DataType.utf8_view)]
      blobs = [V::VariantEncoder.encode_json_blob(%({"a":1}))] of Bytes?
      expect_raises(ArgumentError, /Duplicate/) { V::VariantShredder.shred(blobs, specs, pool: pool) }
      pool.live_allocations.should eq(0)
    end

    it "leaves integers a Float64 column cannot hold in the residual" do
      docs = [%({"x":1.5}), %({"x":9007199254740993})]
      shred_json(docs, [V::ShreddedFieldSpec.new("x", Arrow::DataType.float64)]) do |column|
        column.reconstruct_json(1).should eq(docs[1])
      end
    end

    it "does not prune a matching row next to 2**53" do
      shred_json([%({"x":9007199254740993})], [V::ShreddedFieldSpec.new("x", Arrow::DataType.int64)]) do |column|
        column.can_prune_range?("x", min: 9007199254740992.0, min_inclusive: false).should be_false
        column.can_prune_range?("x", min: 9007199254740994.0, min_inclusive: true).should be_true
      end
    end
  end
end
