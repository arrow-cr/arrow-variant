require "base64"
require "file_utils"
require "json"
require "../src/querious-variant"

# Self-contained external interoperability validation for querious-variant:
#   - Crystal VariantEncoder -> Rust parquet-variant 58 (.with_full_validation()) across 8 rich cases
#     (primitives, strings/unicode, nested objects, arrays, typed decimals/dates/timestamps/binary,
#      nulls, OTel span attrs, wide 300-key object)
#   - Rust parquet-variant 58 -> Crystal VariantRef JSON + typed getters + zero-copy get_path
#
# Run from shards/querious-variant:
#   crystal run -Dexecution_context interop/validate.cr

INTEROP_RS_DIR      = File.expand_path("rs", __DIR__)
INTEROP_RS_MANIFEST = File.join(INTEROP_RS_DIR, "Cargo.toml")
INTEROP_RS_BIN      = File.join(INTEROP_RS_DIR, "target", "release", "variant_interop_rs")

def run_cmd(cmd : String, args : Array(String), chdir : String? = nil) : {Int32, String, String}
  out_io = IO::Memory.new
  err_io = IO::Memory.new
  status = Process.run(cmd, args, output: out_io, error: err_io, chdir: chdir)
  {status.exit_code, out_io.to_s, err_io.to_s}
end

def rust_validator_stale? : Bool
  return true unless File.exists?(INTEROP_RS_BIN)
  bin_mtime = File.info(INTEROP_RS_BIN).modification_time
  [INTEROP_RS_MANIFEST, File.join(INTEROP_RS_DIR, "src", "main.rs")].any? do |src|
    File.exists?(src) && File.info(src).modification_time > bin_mtime
  end
end

def ensure_rust_validator! : String
  if rust_validator_stale?
    puts "  · Building Rust validator (#{INTEROP_RS_MANIFEST})..."
    STDOUT.flush
    cargo = Process.find_executable("cargo") || raise "cargo not found in PATH"
    code, out_s, err_s = run_cmd(cargo, ["build", "--release", "--manifest-path", INTEROP_RS_MANIFEST])
    unless code == 0
      raise "cargo build failed (exit=#{code}):\n#{err_s}\n#{out_s}"
    end
  end
  INTEROP_RS_BIN
end

def normalize_utc_rfc3339(s : String) : String
  if s.ends_with?("+00:00")
    s[0...-6]
  elsif s.ends_with?("Z")
    s[0...-1]
  else
    s
  end
end

def json_semantic_eq(actual : JSON::Any, expected : JSON::Any) : Bool
  a = actual.raw
  b = expected.raw
  case {a, b}
  when {Nil, Nil}
    true
  when {Bool, Bool}
    a == b
  when {String, String}
    return true if a == b
    if (a.ends_with?("+00:00") || a.ends_with?("Z")) && (b.ends_with?("+00:00") || b.ends_with?("Z"))
      return normalize_utc_rfc3339(a) == normalize_utc_rfc3339(b)
    end
    false
  when {Int64, Int64}
    a == b
  when {Float64, Float64}
    return true if a == b
    diff = (a - b).abs
    scale = Math.max(Math.max(a.abs, b.abs), 1.0)
    diff <= 1e-12 * scale
  when {Int64, Float64}
    af = a.to_f64
    diff = (af - b).abs
    scale = Math.max(Math.max(af.abs, b.abs), 1.0)
    diff <= 1e-12 * scale
  when {Float64, Int64}
    bf = b.to_f64
    diff = (a - bf).abs
    scale = Math.max(Math.max(a.abs, bf.abs), 1.0)
    diff <= 1e-12 * scale
  when {Array(JSON::Any), Array(JSON::Any)}
    return false unless a.size == b.size
    a.each_with_index do |av, idx|
      return false unless json_semantic_eq(av, b[idx])
    end
    true
  when {Hash(String, JSON::Any), Hash(String, JSON::Any)}
    return false unless a.size == b.size
    a.each do |k, av|
      bv = b[k]?
      return false unless bv
      return false unless json_semantic_eq(av, bv)
    end
    true
  else
    false
  end
end

def assert_eq(actual, expected, label : String, errors : Array(String)) : Nil
  unless actual == expected
    errors << "#{label}: expected #{expected.inspect}, got #{actual.inspect}"
  end
end

puts "========================================================================"
puts "[querious-variant] External Interop Validation (parquet-variant 58)"
puts "========================================================================"
STDOUT.flush

t0 = Time.instant
work_dir = File.tempname("querious_variant_interop")
Dir.mkdir_p(work_dir)
errors = [] of String

begin
  rust_bin = ensure_rust_validator!

  var_crystal_dir = File.join(work_dir, "variant_crystal")
  var_rust_dir = File.join(work_dir, "variant_rust")
  Dir.mkdir_p(var_crystal_dir)
  Dir.mkdir_p(var_rust_dir)

  wide_obj = Hash(String, JSON::Any).new
  300.times do |i|
    key = sprintf("k_%03d", i)
    wide_obj[key] = if i % 3 == 0
                      JSON::Any.new(i.to_i64)
                    elsif i % 3 == 1
                      JSON::Any.new(sprintf("val_%03d", i))
                    else
                      JSON::Any.new(i % 2 == 0)
                    end
  end
  large_arr = Array(JSON::Any).new(300) { |i| JSON::Any.new(i.to_i64) }

  json_cases = [
    {"01_primitives", %({"null_v":null,"bool_t":true,"bool_f":false,"i8":42,"i16":12000,"i32":-999999,"neg_i64":-1234567890123,"zero":0,"dbl":3.141592653589793})},
    {"02_strings_unicode", JSON.build do |j|
      j.object do
        j.field "empty", ""
        j.field "short", "hello"
        j.field "boundary_63", "a" * 63
        j.field "boundary_64", "b" * 64
        j.field "long", "x" * 512
        j.field "unicode", "héllo 🚀 世界"
      end
    end},
    {"03_nested_objects", %({"level1":{"level2":{"level3":{"flag":true,"count":99,"empty_obj":{}},"tag":"deep"},"ratio":0.25},"top":"root"})},
    {"04_arrays", JSON.build do |j|
      j.object do
        j.field "empty" { j.array { } }
        j.field "ints" { j.array { [1, 2, 3, -4, 500000].each { |v| j.number(v) } } }
        j.field "mixed" do
          j.array do
            j.null
            j.bool(true)
            j.bool(false)
            j.number(1)
            j.number(-2.5)
            j.string("abc")
            j.object { j.field "k", "v" }
            j.array do
              j.number(10)
              j.number(20)
            end
          end
        end
        j.field "large_300" { j.array { large_arr.each { |v| j.number(v.as_i64) } } }
      end
    end},
    {"06_nulls", %({"a":null,"b":null,"nested":{"c":null,"d":[null,null]},"present":"ok"})},
    {"07_otel_span_attrs", %({"http":{"method":"POST","route":"/api/v1/query","status_code":200,"response_bytes":48291},"service":{"name":"querious-gateway","version":"0.9.0"},"tags":["prod","us-east","tier-1"],"sampled":true,"error":null})},
    {"08_wide_object_300_keys", JSON::Any.new(wide_obj).to_json},
  ]

  json_cases.each do |name, json_str|
    meta, val = Querious::Variant::VariantEncoder.encode_json(json_str)
    File.write(File.join(var_crystal_dir, "#{name}.meta.bin"), meta)
    File.write(File.join(var_crystal_dir, "#{name}.val.bin"), val)
    File.write(File.join(var_crystal_dir, "#{name}.expected.json"), json_str)
  end

  # Case 05: Typed Variant primitives (Decimal4, Decimal8, Decimal16, Date, Timestamp UTC, TimestampNTZ, Binary)
  typed_bin = Bytes[0x00_u8, 0x01_u8, 0x7F_u8, 0x80_u8, 0xFE_u8, 0xFF_u8, 0x42_u8]
  typed_date_days = 20_162_i32 # 2025-03-15
  typed_ts_us = 1_742_042_096_789_012_i64
  typed_val = Querious::Variant::VariantValue.new({
    "dec4"   => Querious::Variant::VariantValue.new(Querious::Variant::VariantDecimal.new(12345_i128, 2_u8)),
    "dec8"   => Querious::Variant::VariantValue.new(Querious::Variant::VariantDecimal.new(-9876543210_i128, 4_u8)),
    "dec16"  => Querious::Variant::VariantValue.new(Querious::Variant::VariantDecimal.new(1234567890123456789012_i128, 6_u8)),
    "date"   => Querious::Variant::VariantValue.new(Querious::Variant::VariantDate.new(typed_date_days)),
    "ts_utc" => Querious::Variant::VariantValue.new(Querious::Variant::VariantTimestamp.new(typed_ts_us)),
    "ts_ntz" => Querious::Variant::VariantValue.new(Querious::Variant::VariantTimestampNTZ.new(typed_ts_us)),
    "bin"    => Querious::Variant::VariantValue.new(typed_bin),
  })
  t_meta, t_val = Querious::Variant::VariantEncoder.encode(typed_val)
  t_expected = Querious::Variant::VariantRef.new(t_meta, t_val).to_json
  File.write(File.join(var_crystal_dir, "05_typed_primitives.meta.bin"), t_meta)
  File.write(File.join(var_crystal_dir, "05_typed_primitives.val.bin"), t_val)
  File.write(File.join(var_crystal_dir, "05_typed_primitives.expected.json"), t_expected)

  puts "  · Crystal encoded 8 rich Variant cases (including typed decimals, dates, timestamps, binary)"

  # Direction 1: Crystal -> Rust parquet-variant 58 (.with_full_validation())
  code, out_s, err_s = run_cmd(rust_bin, [var_crystal_dir, var_rust_dir])
  if code == 0
    rust_rep = JSON.parse(out_s)
    c_ver = rust_rep["crystal_verified"].as_i
    r_wr = rust_rep["rust_written"].as_i
    assert_eq(c_ver, 8, "Rust verified Crystal cases", errors)
    assert_eq(r_wr, 8, "Rust written reference cases", errors)
    puts "  · Crystal -> Rust parquet-variant 58 PASS (verified #{c_ver}/8 cases with .with_full_validation())"
  else
    errors << "Crystal -> Rust parquet-variant failed (exit=#{code}): #{err_s.strip}\n#{out_s.strip}"
  end

  # Direction 2: Rust parquet-variant 58 -> Crystal VariantRef + VariantRef#get_path
  rust_stems = Dir.glob(File.join(var_rust_dir, "*.meta.bin")).map { |p| File.basename(p, ".meta.bin") }.sort
  assert_eq(rust_stems.size, 8, "Rust Variant case count", errors)

  rust_stems.each do |stem|
    meta_bytes = File.read(File.join(var_rust_dir, "#{stem}.meta.bin")).to_slice
    val_bytes = File.read(File.join(var_rust_dir, "#{stem}.val.bin")).to_slice
    expected = JSON.parse(File.read(File.join(var_rust_dir, "#{stem}.expected.json")))

    vref = Querious::Variant::VariantRef.new(meta_bytes, val_bytes)
    actual = JSON.parse(vref.to_json)
    unless json_semantic_eq(actual, expected)
      errors << "Rust -> Crystal JSON mismatch on #{stem} (expected=#{expected}, actual=#{actual})"
    end

    case stem
    when "02_strings_unicode"
      assert_eq(vref.get_path("$.boundary_63").try(&.as_str).try(&.bytesize), 63, "get_path boundary_63", errors)
      assert_eq(vref.get_path("$.boundary_64").try(&.as_str).try(&.bytesize), 64, "get_path boundary_64", errors)
      assert_eq(vref.get_path("$.unicode").try(&.as_str), "héllo 🚀 世界", "get_path unicode", errors)
    when "03_nested_objects"
      assert_eq(vref.get_path("$.level1.level2.level3.count").try(&.as_i64), 99_i64, "get_path nested count", errors)
      assert_eq(vref.get_path("$.level1.level2.tag").try(&.as_str), "deep", "get_path nested tag", errors)
    when "04_arrays"
      assert_eq(vref.get_path("$.large_300[299]").try(&.as_i64), 299_i64, "get_path large_300[299]", errors)
      assert_eq(vref.get_path("$.mixed[6].k").try(&.as_str), "v", "get_path mixed[6].k", errors)
    when "05_typed_primitives"
      d4 = vref.get_path("$.dec4").try(&.as_decimal)
      assert_eq(d4, Querious::Variant::VariantDecimal.new(12345_i128, 2_u8), "get_path dec4", errors)
      d8 = vref.get_path("$.dec8").try(&.as_decimal)
      assert_eq(d8, Querious::Variant::VariantDecimal.new(-9876543210_i128, 4_u8), "get_path dec8", errors)
      d16 = vref.get_path("$.dec16").try(&.as_decimal)
      assert_eq(d16, Querious::Variant::VariantDecimal.new(1234567890123456789012_i128, 6_u8), "get_path dec16", errors)
      assert_eq(vref.get_path("$.date").try(&.as_date_days), typed_date_days, "get_path date", errors)
      assert_eq(vref.get_path("$.ts_utc").try(&.as_timestamp_us), typed_ts_us, "get_path ts_utc", errors)
      assert_eq(vref.get_path("$.ts_ntz").try(&.as_timestamp_us), typed_ts_us, "get_path ts_ntz", errors)
      assert_eq(vref.get_path("$.bin").try(&.as_bytes), typed_bin, "get_path bin", errors)
    when "06_nulls"
      assert_eq(vref.get_path("$.nested.d[1]").try(&.null?), true, "get_path nested.d[1] null?", errors)
      assert_eq(vref.get_path("$.present").try(&.as_str), "ok", "get_path present", errors)
    when "07_otel_span_attrs"
      assert_eq(vref.get_path("$.http.status_code").try(&.as_i64), 200_i64, "get_path http.status_code", errors)
      assert_eq(vref.get_path("$.tags[1]").try(&.as_str), "us-east", "get_path tags[1]", errors)
    when "08_wide_object_300_keys"
      assert_eq(vref.get_path("$.k_000").try(&.as_i64), 0_i64, "get_path k_000", errors)
      assert_eq(vref.get_path("$.k_298").try(&.as_str), "val_298", "get_path k_298", errors)
    end
  end
  if errors.empty?
    puts "  · Rust -> Crystal VariantRef PASS (all #{rust_stems.size}/8 cases + typed getters + VariantRef#get_path)"
  end
ensure
  FileUtils.rm_rf(work_dir)
end

elapsed_ms = (Time.instant - t0).total_milliseconds.round(1)
if errors.empty?
  puts "=> PASS (#{elapsed_ms}ms)"
  exit(0)
else
  puts "=> FAIL (#{elapsed_ms}ms)"
  errors.each { |e| puts "   ERROR: #{e}" }
  exit(1)
end
