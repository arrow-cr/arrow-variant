require "spec"
require "../src/querious-variant"

def with_checked_pool(& : Querious::Columnar::MemoryPool ->)
  pool = Querious::Columnar::MemoryPool.new(max_cache_bytes: 0_i64)
  begin
    yield pool
  ensure
    pool.used_bytes.should eq(0_i64)
  end
end
