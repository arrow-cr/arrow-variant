require "json"
require "../src/querious-variant"

private struct BenchResult
  include JSON::Serializable

  getter name : String
  getter iterations : Int32
  getter min_ms : Float64
  getter median_ms : Float64
  getter p95_ms : Float64
  getter ops_per_sec : Float64
  getter items_per_sec : Float64
  getter unit : String

  def initialize(
    @name : String,
    @iterations : Int32,
    @min_ms : Float64,
    @median_ms : Float64,
    @p95_ms : Float64,
    @ops_per_sec : Float64,
    @items_per_sec : Float64,
    @unit : String,
  )
  end
end

private struct BenchReport
  include JSON::Serializable

  getter shard : String
  getter benchmarks : Array(BenchResult)

  def initialize(@shard : String, @benchmarks : Array(BenchResult))
  end
end

private def run_bench(
  name : String,
  items_per_iter : Int64,
  unit : String,
  warmup : Int32 = 2,
  iterations : Int32 = 10,
  &block : -> Nil
) : BenchResult
  warmup.times { block.call }

  samples = Array(Float64).new(iterations)
  iterations.times do
    t0 = Time.instant
    block.call
    samples << (Time.instant - t0).total_milliseconds
  end

  samples.sort!
  min_ms = samples.first
  median_ms = if samples.size.odd?
                samples[samples.size // 2]
              else
                (samples[samples.size // 2 - 1] + samples[samples.size // 2]) / 2.0
              end
  p95_idx = ((samples.size - 1) * 0.95).ceil.to_i
  p95_ms = samples[Math.min(p95_idx, samples.size - 1)]

  ops_per_sec = median_ms > 0.0 ? 1000.0 / median_ms : 0.0
  items_per_sec = items_per_iter.to_f64 * ops_per_sec

  BenchResult.new(
    name: name,
    iterations: iterations,
    min_ms: min_ms.round(3),
    median_ms: median_ms.round(3),
    p95_ms: p95_ms.round(3),
    ops_per_sec: ops_per_sec.round(1),
    items_per_sec: items_per_sec.round(1),
    unit: unit,
  )
end

private def print_report(report : BenchReport, json_mode : Bool) : Nil
  if json_mode
    puts report.to_json
    return
  end

  puts "=== #{report.shard} benchmarks ==="
  puts "%-34s %5s %10s %10s %10s %14s %s" % {"benchmark", "iters", "min(ms)", "med(ms)", "p95(ms)", "throughput", "unit"}
  puts "-" * 96
  report.benchmarks.each do |b|
    puts "%-34s %5d %10.3f %10.3f %10.3f %14.1f %s" % {
      b.name, b.iterations, b.min_ms, b.median_ms, b.p95_ms, b.items_per_sec, b.unit,
    }
  end
end

json_mode = ARGV.includes?("--json")
results = [] of BenchResult
sink = 0_i64
pool = Querious::Columnar::MemoryPool.new

# Build 10k realistic nested semi-structured event JSON documents
event_types = ["page_view", "add_to_cart", "checkout", "search", "login"]
regions = ["us-east-1", "us-west-2", "eu-west-1", "ap-south-1"]
json_docs = Array(String).new(10_000) do |i|
  %({"event":"#{event_types[i % event_types.size]}","region":"#{regions[i % regions.size]}","user":{"id":#{1000 + i},"vip":#{i % 5 == 0}},"metrics":{"latency_ms":#{(i % 250) + 0.5},"bytes":#{128 + (i % 4096)}},"tags":["web","v2"]})
end

# 1. Encode 10k JSON docs -> Binary Variant blobs
blobs = Array(Bytes?).new(json_docs.size)
results << run_bench("variant_encode_json_10k", 10_000_i64, "docs/s", warmup: 2, iterations: 10) do
  blobs.clear
  json_docs.each do |doc|
    b = Querious::Variant::VariantEncoder.encode_json_blob(doc)
    blobs << b
    sink &+= b.size.to_i64
  end
end

# 2. Zero-copy VariantRef path lookup across 10k docs ($.user.id + $.metrics.latency_ms)
results << run_bench("variant_ref_get_path_10k", 10_000_i64, "lookups/s", warmup: 2, iterations: 20) do
  sum = 0_i64
  blobs.each do |b|
    next unless b
    ref = Querious::Variant::VariantRef.from_blob(b)
    if id_ref = ref.get_path("$.user.id")
      sum &+= id_ref.as_i64 || 0_i64
    end
  end
  sink &+= sum
end

# 3. VariantShredder auto-shred 10k docs -> typed subcolumns + residual
results << run_bench("variant_shred_10k", 10_000_i64, "docs/s", warmup: 2, iterations: 10) do
  shredded = Querious::Variant::VariantShredder.shred(blobs, pool: pool)
  begin
    uid_col = shredded.get_path_column("user.id").as(Querious::Columnar::Int64Array)
    sink &+= uid_col.length.to_i64
  ensure
    shredded.release
  end
end

# 4. Vectorized SQL variant_get_int + variant_get_str over 10k Variant rows
session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
Querious::Variant::VariantFunctions.register_all(session)
v_schema = Querious::Columnar::Schema.new([
  Querious::Columnar::Field.new("payload", Querious::Columnar::DataType.binary_view, nullable: false),
])
non_null_blobs = blobs.map(&.not_nil!)
v_batch = Querious::Columnar::RecordBatch.new(
  v_schema,
  [Querious::Columnar::BinaryViewArray.from_values(non_null_blobs, pool: pool)] of Querious::Columnar::ColumnArray,
)
tbl = session.register_batches("variant_events", v_schema, [v_batch])
begin
  results << run_bench("sql_variant_udf_agg_10k", 10_000_i64, "rows/s", warmup: 2, iterations: 10) do
    out = session.collect(session.sql(<<-SQL))
      SELECT
        variant_get_str(payload, '$.region') AS region,
        COUNT(*) AS cnt,
        SUM(variant_get_int(payload, '$.user.id')) AS sum_uid
      FROM variant_events
      GROUP BY variant_get_str(payload, '$.region')
    SQL
    begin
      out.each { |b| sink &+= b.row_count.to_i64 }
    ensure
      out.each(&.release)
    end
  end
ensure
  tbl.release
end

raise "unreachable" if sink == -1_i64
print_report(BenchReport.new("querious-variant", results), json_mode)
