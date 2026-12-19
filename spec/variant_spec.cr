require "./spec_helper"

describe Querious::Variant do
  describe "Binary Specification & VariantMetadata" do
    it "encodes spec-compliant v1 metadata with sorted dictionary and variable-width offsets" do
      empty_meta = Querious::Variant::VariantMetadata.empty
      empty_meta.version.should eq(1_u8)
      empty_meta.sorted_strings?.should be_true
      empty_meta.offset_size.should eq(1)
      empty_meta.dictionary_size.should eq(0)
      empty_meta.bytes.should eq(Bytes[0x11_u8, 0x00_u8, 0x00_u8])
      empty_meta.find_field_id("anything").should be_nil

      # Sorted unique dictionary with 1-byte offsets
      meta = Querious::Variant::VariantMetadata.build(["zeta", "alpha", "beta", "alpha"])
      meta.version.should eq(1_u8)
      meta.sorted_strings?.should be_true
      meta.offset_size.should eq(1)
      meta.dictionary_size.should eq(3)
      meta.field_names.should eq(["alpha", "beta", "zeta"])
      meta.find_field_id("alpha").should eq(0)
      meta.find_field_id("beta").should eq(1)
      meta.find_field_id("zeta").should eq(2)
      meta.find_field_id("gamma").should be_nil

      # Larger dictionary exceeding 255 bytes -> automatically uses 2-byte LE offsets
      many_keys = Array(String).new(300) { |i| "field_%04d" % i }
      big_meta = Querious::Variant::VariantMetadata.build(many_keys)
      big_meta.offset_size.should eq(2)
      big_meta.dictionary_size.should eq(300)
      big_meta.find_field_id("field_0000").should eq(0)
      big_meta.find_field_id("field_0150").should eq(150)
      big_meta.find_field_id("field_0299").should eq(299)
      big_meta.find_field_id("field_9999").should be_nil

      # Unsorted dictionary fallback works cleanly too
      unsorted = Querious::Variant::VariantMetadata.build(["c", "a", "b"], sorted: false)
      unsorted.sorted_strings?.should be_false
      unsorted.find_field_id("a").should eq(1)
      unsorted.find_field_id("c").should eq(0)
    end

    it "uses ShortString basic_type=1 for <= 63 bytes and Primitive String=16 for >= 64 bytes" do
      short_str = "a" * 63
      meta_s, val_s = Querious::Variant::VariantEncoder.encode(short_str)
      # Header byte = (63 << 2) | 1 = 0xFD, total length = 1 + 63 = 64 bytes
      val_s.size.should eq(64)
      val_s[0].should eq(((63_u8 << 2) | 1_u8))
      ref_s = Querious::Variant::VariantRef.new(meta_s, val_s)
      ref_s.basic_type.should eq(Querious::Variant::BasicType::ShortString)
      ref_s.type.should eq(Querious::Variant::VariantType::String)
      ref_s.as_str.should eq(short_str)

      long_str = "b" * 64
      meta_l, val_l = Querious::Variant::VariantEncoder.encode(long_str)
      # Header byte = (16 << 2) | 0 = 0x40, followed by 4-byte LE len + 64 bytes = 69 bytes
      val_l.size.should eq(69)
      val_l[0].should eq((16_u8 << 2))
      ref_l = Querious::Variant::VariantRef.new(meta_l, val_l)
      ref_l.basic_type.should eq(Querious::Variant::BasicType::Primitive)
      ref_l.type.should eq(Querious::Variant::VariantType::String)
      ref_l.as_str.should eq(long_str)
    end

    it "encodes and decodes all Variant primitive types (Null, Bool, Int8/16/32/64, Float32/64, Decimal4/8/16, Date, Timestamp/NTZ, Binary)" do
      # Null
      m, v = Querious::Variant::VariantEncoder.encode(nil)
      r = Querious::Variant::VariantRef.new(m, v)
      r.null?.should be_true
      r.type.should eq(Querious::Variant::VariantType::Null)
      r.to_json.should eq("null")

      # Booleans
      m_t, v_t = Querious::Variant::VariantEncoder.encode(true)
      Querious::Variant::VariantRef.new(m_t, v_t).as_bool.should be_true
      m_f, v_f = Querious::Variant::VariantEncoder.encode(false)
      Querious::Variant::VariantRef.new(m_f, v_f).as_bool.should be_false

      # Minimal integer widths
      [
        {42_i64, Querious::Variant::VariantType::Int8, 2},
        {1_000_i64, Querious::Variant::VariantType::Int16, 3},
        {100_000_i64, Querious::Variant::VariantType::Int32, 5},
        {5_000_000_000_i64, Querious::Variant::VariantType::Int64, 9},
      ].each do |(num, expected_type, expected_len)|
        mi, vi = Querious::Variant::VariantEncoder.encode(num)
        vi.size.should eq(expected_len)
        ri = Querious::Variant::VariantRef.new(mi, vi)
        ri.type.should eq(expected_type)
        ri.as_i64.should eq(num)
        ri.as_f64.should eq(num.to_f64)
      end

      # Float32 & Float64
      mf32, vf32 = Querious::Variant::VariantEncoder.encode(1.5_f32)
      rf32 = Querious::Variant::VariantRef.new(mf32, vf32)
      rf32.type.should eq(Querious::Variant::VariantType::Float32)
      rf32.as_f64.not_nil!.should be_close(1.5, 1e-6)

      mf64, vf64 = Querious::Variant::VariantEncoder.encode(3.1415926535)
      rf64 = Querious::Variant::VariantRef.new(mf64, vf64)
      rf64.type.should eq(Querious::Variant::VariantType::Float64)
      rf64.as_f64.not_nil!.should be_close(3.1415926535, 1e-9)

      # Binary
      raw_bin = Bytes[0xDE_u8, 0xAD_u8, 0xBE_u8, 0xEF_u8]
      mb, vb = Querious::Variant::VariantEncoder.encode(raw_bin)
      rb = Querious::Variant::VariantRef.new(mb, vb)
      rb.type.should eq(Querious::Variant::VariantType::Binary)
      rb.as_bytes.should eq(raw_bin)

      # Date, Timestamp, TimestampNTZ
      dt = Querious::Variant::VariantDate.new(19_723) # 2024-01-01
      md, vd = Querious::Variant::VariantEncoder.encode(dt)
      rd = Querious::Variant::VariantRef.new(md, vd)
      rd.type.should eq(Querious::Variant::VariantType::Date)
      rd.as_date_days.should eq(19_723)
      rd.to_json.should eq(%("2024-01-01"))

      ts = Time.utc(2025, 6, 15, 12, 30, 45, nanosecond: 123_456_000)
      mts, vts = Querious::Variant::VariantEncoder.encode(ts)
      rts = Querious::Variant::VariantRef.new(mts, vts)
      rts.type.should eq(Querious::Variant::VariantType::Timestamp)
      rts.as_time.not_nil!.to_unix.should eq(ts.to_unix)
      rts.as_timestamp_us.should eq(ts.to_unix * 1_000_000_i64 + 123_456_i64)

      ntz = Querious::Variant::VariantTimestampNTZ.from_time(ts)
      m_ntz, v_ntz = Querious::Variant::VariantEncoder.encode(ntz)
      r_ntz = Querious::Variant::VariantRef.new(m_ntz, v_ntz)
      r_ntz.type.should eq(Querious::Variant::VariantType::TimestampNTZ)
      r_ntz.as_timestamp_us.should eq(ntz.micros)

      # Decimal4, Decimal8, Decimal16 (including negative values)
      [
        Querious::Variant::VariantDecimal.new(12345_i128, 2_u8),
        Querious::Variant::VariantDecimal.new(-9_876_543_210_123_i128, 4_u8),
        Querious::Variant::VariantDecimal.new(123_456_789_012_345_678_901_234_i128, 6_u8),
      ].each do |dec|
        mdec, vdec = Querious::Variant::VariantEncoder.encode(dec)
        rdec = Querious::Variant::VariantRef.new(mdec, vdec)
        rdec.type.should eq(Querious::Variant::VariantType::Decimal)
        rdec.as_decimal.should eq(dec)
      end
    end

    it "navigates nested objects & arrays zero-copy via VariantRef#get, get_index, get_path and round-trips JSON" do
      json = %({"z":1,"a":{"b":[{"c":"hello","d":true},{"c":"world","d":false}],"dotted.key":99.5},"empty":[],"null_v":null})
      blob = Querious::Variant::VariantEncoder.encode_json_blob(json)
      ref = Querious::Variant::VariantRef.from_blob(blob)

      ref.type.should eq(Querious::Variant::VariantType::Object)
      ref.size.should eq(4)

      # Direct zero-copy field access
      ref.get("z").not_nil!.as_i64.should eq(1_i64)
      ref.get("missing").should be_nil

      # Array O(1) indexing + JSONPath navigation
      ref.get_path("$.a.b[0].c").not_nil!.as_str.should eq("hello")
      ref.get_path("$.a.b[1].d").not_nil!.as_bool.should be_false
      ref.get_path("a.b[1].c").not_nil!.as_str.should eq("world")
      ref.get_path("$['a']['dotted.key']").not_nil!.as_f64.not_nil!.should be_close(99.5, 1e-9)
      ref.get_path("$.null_v").not_nil!.null?.should be_true
      ref.get_path("$.a.b[99]").should be_nil
      ref.get_path("$").not_nil!.type.should eq(Querious::Variant::VariantType::Object)

      # Large object (> 255 fields) & large array (> 255 elements)
      big_obj = Hash(String, Querious::Variant::VariantValue).new
      300.times { |i| big_obj["k_%03d" % i] = Querious::Variant::VariantValue.new(i.to_i64) }
      big_arr = Array(Querious::Variant::VariantValue).new(300) { |i| Querious::Variant::VariantValue.new(i.to_i64) }
      big_obj["arr"] = Querious::Variant::VariantValue.new(big_arr)
      big_blob = Querious::Variant::VariantEncoder.encode_blob(big_obj)
      big_ref = Querious::Variant::VariantRef.from_blob(big_blob)
      big_ref.size.should eq(301)
      big_ref.get("k_275").not_nil!.as_i64.should eq(275_i64)
      big_ref.get_path("$.arr[299]").not_nil!.as_i64.should eq(299_i64)

      # Lossless JSON round-trip
      JSON.parse(ref.to_json).should eq(JSON.parse(json))
    end

    it "fast JSON encoder matches DOM encoder byte-for-byte across escapes, surrogates, edge numbers, duplicate keys, and wide containers" do
      cases = [
        %({}),
        %([]),
        %(null),
        %(true),
        %(false),
        %(-9223372036854775808),
        %(9223372036854775807),
        %({"esc":"line1\\nline2\\t\\"quoted\\"\\\\slash\\/\\b\\f\\r","uni":"\\u00e9\\uD83D\\uDE80","k\\"1":1.25e2,"neg":-0.0,"big_f":3.141592653589793}),
        %({"dup":1,"other":"ok","dup":2}),
        JSON.build do |j|
          j.object do
            300.times { |i| j.field("k_%03d" % i, i) }
            j.field("arr") { j.array { 300.times { |i| j.number(i) } } }
          end
        end,
      ]
      cases.each do |doc|
        m_fast, v_fast = Querious::Variant::VariantEncoder.encode_json(doc)
        m_dom, v_dom = Querious::Variant::VariantEncoder.encode_json_any(JSON.parse(doc))
        m_fast.should eq(m_dom)
        v_fast.should eq(v_dom)
        JSON.parse(Querious::Variant::VariantRef.new(m_fast, v_fast).to_json).should eq(JSON.parse(doc))
      end

      expect_raises(JSON::ParseException) { Querious::Variant::VariantEncoder.encode_json("") }
      expect_raises(JSON::ParseException) { Querious::Variant::VariantEncoder.encode_json(%({"a":1,})) }
      expect_raises(JSON::ParseException) { Querious::Variant::VariantEncoder.encode_json(%({"a":01})) }
      expect_raises(JSON::ParseException) { Querious::Variant::VariantEncoder.encode_json(%({} trailing)) }
    end

    it "serializes to RFC 8259 JSON across escapes, control chars, unicode, extreme ints/floats, all primitives, and >4 KiB buffer spill" do
      # 1. All control characters 0x00..0x1F, quotes, backslashes at various SWAR offsets + unicode
      ctrl_str = String.build do |io|
        (0..0x1F).each { |c| io.write_byte(c.to_u8) }
        io << "\"quote\"\\slash\\end"
      end
      unicode_str = "café_日本語_🚀_0123456789_é"
      long_escaped = ("abcdefgh" * 10) + "\"\\\n\t\r\b\f\u0000\u001f" + ("ijklmnop" * 10) + "🚀"

      esc_obj = Hash(String, Querious::Variant::VariantValue).new
      esc_obj["ctrl"] = Querious::Variant::VariantValue.new(ctrl_str)
      esc_obj["uni"] = Querious::Variant::VariantValue.new(unicode_str)
      esc_obj["long_esc"] = Querious::Variant::VariantValue.new(long_escaped)
      esc_obj["k\"\\n\t\u0001"] = Querious::Variant::VariantValue.new("val\"\\")
      # Escape at every byte position 0..11 to exercise 8-byte SWAR, 4-byte SWAR, and scalar tail
      (0..11).each do |pos|
        s = ("a" * pos) + "\"" + ("b" * (12 - pos))
        esc_obj["pos_%02d" % pos] = Querious::Variant::VariantValue.new(s)
      end

      m_esc, v_esc = Querious::Variant::VariantEncoder.encode(esc_obj)
      ref_esc = Querious::Variant::VariantRef.new(m_esc, v_esc)
      json_esc = ref_esc.to_json
      json_esc.ascii_only?.should be_false
      json_esc.size.should be < json_esc.bytesize
      JSON.parse(json_esc)["ctrl"].as_s.should eq(ctrl_str)
      JSON.parse(json_esc)["uni"].as_s.should eq(unicode_str)
      JSON.parse(json_esc)["long_esc"].as_s.should eq(long_escaped)
      JSON.parse(json_esc)["k\"\\n\t\u0001"].as_s.should eq("val\"\\")
      (0..11).each do |pos|
        JSON.parse(json_esc)["pos_%02d" % pos].as_s.should eq(("a" * pos) + "\"" + ("b" * (12 - pos)))
      end

      # Verify to_json(io) matches to_json byte-for-byte
      io_out = IO::Memory.new
      ref_esc.to_json(io_out)
      io_out.to_s.should eq(json_esc)

      # Verify byte-for-byte parity with JSON::Builder path (`write_json`)
      jb_str = JSON.build { |jb| ref_esc.write_json(jb) }
      json_esc.should eq(jb_str)

      # 2. Extreme & boundary integers across Int8/16/32/64
      [
        Int8::MIN.to_i64, Int8::MAX.to_i64,
        Int16::MIN.to_i64, Int16::MAX.to_i64,
        Int32::MIN.to_i64, Int32::MAX.to_i64,
        Int64::MIN, Int64::MAX,
        0_i64, 1_i64, 9_i64, 10_i64, 99_i64, 100_i64, 999_i64, 1000_i64,
        -1_i64, -9_i64, -10_i64, -99_i64, -100_i64, -999_i64, -1000_i64,
      ].each do |n|
        mn, vn = Querious::Variant::VariantEncoder.encode(n)
        rn = Querious::Variant::VariantRef.new(mn, vn)
        rn.to_json.should eq(n.to_s)
      end

      # 3. Floats: byte-for-byte parity with Crystal Float64#to_s + NaN/Inf -> null
      [
        0.0, -0.0, 1.5, -1.5, 100.0, 0.1, 0.2, 0.3, 0.0001, 0.00001, 0.0005, 0.00005,
        1e14, 1e15, 1e16, -1e15, 3.141592653589793, -123456.789,
        Float64::MAX, Float64::MIN, Float64::MIN_POSITIVE, 5e-324,
      ].each do |f|
        mf, vf = Querious::Variant::VariantEncoder.encode(f)
        rf = Querious::Variant::VariantRef.new(mf, vf)
        rf.to_json.should eq(f.to_s)
      end
      [Float64::NAN, Float64::INFINITY, -Float64::INFINITY].each do |nf|
        mnf, vnf = Querious::Variant::VariantEncoder.encode(nf)
        Querious::Variant::VariantRef.new(mnf, vnf).to_json.should eq("null")
      end
      mf32, vf32 = Querious::Variant::VariantEncoder.encode(2.25_f32)
      Querious::Variant::VariantRef.new(mf32, vf32).to_json.should eq(2.25_f32.to_f64.to_s)

      # 4. All remaining Variant primitives match JSON::Builder output byte-for-byte
      rich = Hash(String, Querious::Variant::VariantValue).new
      rich["null_v"] = Querious::Variant::VariantValue.new(nil)
      rich["t"] = Querious::Variant::VariantValue.new(true)
      rich["f"] = Querious::Variant::VariantValue.new(false)
      rich["d4"] = Querious::Variant::VariantValue.new(Querious::Variant::VariantDecimal.new(12345_i128, 2_u8))
      rich["d8"] = Querious::Variant::VariantValue.new(Querious::Variant::VariantDecimal.new(-9_876_543_210_123_i128, 4_u8))
      rich["d16"] = Querious::Variant::VariantValue.new(Querious::Variant::VariantDecimal.new(123_456_789_012_345_678_901_234_i128, 6_u8))
      rich["date"] = Querious::Variant::VariantValue.new(Querious::Variant::VariantDate.new(19_723))
      rich["ts"] = Querious::Variant::VariantValue.new(Querious::Variant::VariantTimestamp.from_time(Time.utc(2025, 6, 15, 12, 30, 45, nanosecond: 123_456_000)))
      rich["ntz"] = Querious::Variant::VariantValue.new(Querious::Variant::VariantTimestampNTZ.from_time(Time.utc(2025, 6, 15, 12, 30, 45, nanosecond: 654_321_000)))
      rich["bin"] = Querious::Variant::VariantValue.new(Bytes[0xDE_u8, 0xAD_u8, 0xBE_u8, 0xEF_u8])
      rich["arr"] = Querious::Variant::VariantValue.new([
        Querious::Variant::VariantValue.new(1_i64),
        Querious::Variant::VariantValue.new([] of Querious::Variant::VariantValue),
        Querious::Variant::VariantValue.new({} of String => Querious::Variant::VariantValue),
      ])
      mr, vr = Querious::Variant::VariantEncoder.encode(rich)
      rr = Querious::Variant::VariantRef.new(mr, vr)
      rr.to_json.should eq(JSON.build { |jb| rr.write_json(jb) })

      # 5. Large >4 KiB Variant spilling stack buffer cleanly to off-GC heap buffer
      large_json = JSON.build do |jb|
        jb.object do
          jb.field "items" do
            jb.array do
              200.times do |i|
                jb.object do
                  jb.field "id", i
                  jb.field "msg", "row_#{i}_\"escaped\"_\\path\\_é_🚀_" + ("x" * 40)
                  jb.field "score", i.to_f64 * 0.125 + 0.5
                end
              end
            end
          end
        end
      end
      large_json.bytesize.should be > 16_000
      ml, vl = Querious::Variant::VariantEncoder.encode_json(large_json)
      rl = Querious::Variant::VariantRef.new(ml, vl)
      out_large = rl.to_json
      out_large.bytesize.should be > 16_000
      JSON.parse(out_large).should eq(JSON.parse(large_json))

      io_large = IO::Memory.new
      rl.to_json(io_large)
      io_large.to_s.should eq(out_large)
    end
  end

  describe "VariantShredder & ShreddedVariantColumn" do
    it "auto-infers hot keys, shreds into typed subcolumns + residual, prunes via zone maps, and leaks zero memory" do
      with_checked_pool do |pool|
        docs = [
          %({"event":"click","user":{"id":101},"latency_ms":12.5,"ok":true,"extra":"x1"}),
          %({"event":"view","user":{"id":205},"latency_ms":20,"ok":true}),
          %({"event":"click","user":{"id":150},"latency_ms":8.25,"ok":false,"rare_tag":"beta"}),
          %({"event":"purchase","user":{"id":300},"latency_ms":45.0,"ok":true}),
        ]
        blobs = docs.map { |d| Querious::Variant::VariantEncoder.encode_json_blob(d).as(Bytes?) }

        shredded = Querious::Variant::VariantShredder.shred(blobs, pool: pool)
        begin
          shredded.length.should eq(4)
          shredded.shredded_paths.should eq(["event", "latency_ms", "ok", "user.id"])

          # Typed subcolumns directly accessible with zero JSON decode!
          uid_col = shredded.get_path_column("$.user.id").as(Querious::Columnar::Int64Array)
          uid_col.to_a.should eq([101_i64, 205_i64, 150_i64, 300_i64])

          # Int + Float widened cleanly to Float64
          lat_col = shredded.get_path_column("latency_ms").as(Querious::Columnar::Float64Array)
          lat_col[1].not_nil!.should be_close(20.0, 1e-9)

          evt_col = shredded.get_path_column("event").as(Querious::Columnar::Utf8ViewArray)
          evt_col.to_a.should eq(["click", "view", "click", "purchase"])

          ok_col = shredded.get_path_column("ok").as(Querious::Columnar::BooleanArray)
          ok_col.to_a.should eq([true, true, false, true])

          # Sparse keys ("extra", "rare_tag") stay in residual; fully shredded rows have NULL residual!
          shredded.residual.null?(0).should be_false
          shredded.residual.null?(1).should be_true
          shredded.residual.null?(2).should be_false
          shredded.residual.null?(3).should be_true

          # Zone-map min/max pruning
          shredded.can_prune_eq?("user.id", 50_i64).should be_true
          shredded.can_prune_eq?("user.id", 150_i64).should be_false
          shredded.can_prune_eq?("user.id", 500_i64).should be_true
          shredded.can_prune_range?("user.id", min: 301_i64).should be_true
          shredded.can_prune_range?("user.id", max: 100_i64).should be_true
          shredded.can_prune_range?("user.id", min: 200_i64, max: 250_i64).should be_false
          shredded.can_prune_eq?("event", "aaa").should be_true
          shredded.can_prune_eq?("event", "zzz").should be_true
          shredded.can_prune_eq?("event", "click").should be_false

          # 100% lossless JSON reconstruction across every row!
          docs.each_with_index do |orig, idx|
            reconstructed = shredded.reconstruct_json(idx).not_nil!
            JSON.parse(reconstructed).should eq(JSON.parse(orig))
          end
        ensure
          shredded.release
        end
      end
    end

    it "handles schema-driven shredding, type mismatch fallback into residual, SQL NULL rows, and non-object rows losslessly" do
      with_checked_pool do |pool|
        blobs = [
          Querious::Variant::VariantEncoder.encode_json_blob(%({"id":10,"score":1.5})).as(Bytes?),
          Querious::Variant::VariantEncoder.encode_json_blob(%({"id":"not_an_int","score":2.5})).as(Bytes?), # type mismatch!
          nil,                                                                                               # SQL NULL row
          Querious::Variant::VariantEncoder.encode_json_blob(%([1,2,3])).as(Bytes?),                         # non-object array
          Querious::Variant::VariantEncoder.encode_json_blob(%({"id":null,"note":"missing id"})).as(Bytes?), # explicit JSON null
        ]
        specs = [
          Querious::Variant::ShreddedFieldSpec.new("id", Querious::Columnar::DataType.int64),
          Querious::Variant::ShreddedFieldSpec.new("score", Querious::Columnar::DataType.float64),
        ]

        shredded = Querious::Variant::VariantShredder.shred(blobs, schema: specs, pool: pool)
        begin
          id_col = shredded.get_path_column("id").as(Querious::Columnar::Int64Array)
          id_col.to_a.should eq([10_i64, nil, nil, nil, nil])

          # Because row 1 had a type mismatch & row 3 was a non-object, zone-map pruning
          # conservatively refuses to prune (soundness guarantee!).
          shredded.stats_for("id").not_nil!.has_residual_fallback?.should be_true
          shredded.can_prune_eq?("id", 999_i64).should be_false

          # Lossless reconstruction of every single row including mismatch, NULL, array, and explicit null
          JSON.parse(shredded.reconstruct_json(0).not_nil!).should eq(JSON.parse(%({"id":10,"score":1.5})))
          JSON.parse(shredded.reconstruct_json(1).not_nil!).should eq(JSON.parse(%({"id":"not_an_int","score":2.5})))
          shredded.reconstruct_json(2).should be_nil
          JSON.parse(shredded.reconstruct_json(3).not_nil!).should eq(JSON.parse(%([1,2,3])))
          JSON.parse(shredded.reconstruct_json(4).not_nil!).should eq(JSON.parse(%({"id":null,"note":"missing id"})))
        ensure
          shredded.release
        end
      end
    end
  end

  describe Querious::Variant::VariantFunctions do
    it "executes end-to-end SQL queries with all Variant UDFs and zero memory leaks" do
      with_checked_pool do |pool|
        session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
        Querious::Variant::VariantFunctions.register_all(session)

        schema = Querious::Columnar::Schema.new([
          Querious::Columnar::Field.new("id", Querious::Columnar::DataType.int64, nullable: false),
          Querious::Columnar::Field.new("raw_json", Querious::Columnar::DataType.utf8_view, nullable: true),
        ])
        docs = [
          %({"user":{"name":"alice","age":30},"active":true,"score":98.5,"items":[{"price":10},{"price":25}],"meta":null}),
          %({"user":{"name":"bob","age":22},"active":false,"score":84.0,"items":[{"price":5}],"meta":{"tier":"pro"}}),
          nil,
        ]
        batch = Querious::Columnar::RecordBatch.new(
          schema,
          [
            Querious::Columnar::Int64Array.from_values([1_i64, 2_i64, 3_i64], pool: pool),
            Querious::Columnar::Utf8ViewArray.from_nullable(docs, pool: pool),
          ] of Querious::Columnar::ColumnArray,
        )
        tbl = session.register_batches("events", schema, [batch])
        begin
          sql = <<-SQL
            SELECT
              id,
              variant_get_str(to_variant(raw_json), '$.user.name') AS uname,
              variant_get_int(to_variant(raw_json), '$.user.age') AS age,
              variant_get_float(to_variant(raw_json), '$.score') AS score,
              variant_get_bool(to_variant(raw_json), '$.active') AS active,
              variant_get_int(to_variant(raw_json), '$.items[1].price') AS second_price,
              variant_type(to_variant(raw_json), '$.user') AS user_type,
              variant_type(variant_get(to_variant(raw_json), '$.meta')) AS meta_type,
              is_variant_null(to_variant(raw_json), '$.meta') AS meta_is_null,
              is_variant_null(to_variant(raw_json)) AS root_is_null,
              variant_to_json(variant_get(to_variant(raw_json), '$.user')) AS user_json
            FROM events
            ORDER BY id
          SQL

          batches = session.collect(session.sql(sql))
          begin
            batches.sum(&.row_count).should eq(3)
            b = batches[0]
            b["uname"].as(Querious::Columnar::Utf8ViewArray).to_a.should eq(["alice", "bob", nil])
            b["age"].as(Querious::Columnar::Int64Array).to_a.should eq([30_i64, 22_i64, nil])
            b["score"].as(Querious::Columnar::Float64Array)[0].not_nil!.should be_close(98.5, 1e-9)
            b["score"].as(Querious::Columnar::Float64Array)[2].should be_nil
            b["active"].as(Querious::Columnar::BooleanArray).to_a.should eq([true, false, nil])
            b["second_price"].as(Querious::Columnar::Int64Array).to_a.should eq([25_i64, nil, nil])
            b["user_type"].as(Querious::Columnar::Utf8ViewArray).to_a.should eq(["object", "object", nil])
            b["meta_type"].as(Querious::Columnar::Utf8ViewArray).to_a.should eq(["null", "object", nil])
            b["meta_is_null"].as(Querious::Columnar::BooleanArray).to_a.should eq([true, false, true])
            b["root_is_null"].as(Querious::Columnar::BooleanArray).to_a.should eq([false, false, true])
            JSON.parse(b["user_json"].as(Querious::Columnar::Utf8ViewArray)[0].not_nil!).should eq(JSON.parse(%({"age":30,"name":"alice"})))
          ensure
            batches.each(&.release)
          end

          # Filtering & aggregation over Variant columns
          agg_batches = session.collect(session.sql(<<-SQL))
            SELECT COUNT(*) AS cnt, SUM(variant_get_int(to_variant(raw_json), '$.user.age')) AS total_age
            FROM events
            WHERE variant_get_bool(to_variant(raw_json), '$.active') = true
          SQL
          begin
            agg_batches[0]["cnt"].as(Querious::Columnar::Int64Array)[0].should eq(1_i64)
            agg_batches[0]["total_age"].as(Querious::Columnar::Int64Array)[0].should eq(30_i64)
          ensure
            agg_batches.each(&.release)
          end
        ensure
          tbl.release
        end
      end
    end
  end
end
