# Optional consumer benchmark. Requires lrama.cr with its Logos lexer enabled.
# See plans/evidence/dfa-construction-allocations.md for setup and commands.
require "lrama"
require "digest/sha256"

# Count allocation calls in this single-threaded harness, without sampling.
module GC
  @@count_enabled = false
  @@alloc_calls = 0_i64
  @@realloc_calls = 0_i64

  def self.begin_counting : Nil
    @@alloc_calls = 0_i64
    @@realloc_calls = 0_i64
    @@count_enabled = true
  end

  def self.end_counting : Tuple(Int64?, Int64?)
    @@count_enabled = false
    {% if flag?(:allocation_counts) %}
      {@@alloc_calls, @@realloc_calls}
    {% else %}
      {nil, nil}
    {% end %}
  end

  {% if flag?(:allocation_counts) %}
    def self.malloc(size : LibC::SizeT) : Void*
      @@alloc_calls += 1 if @@count_enabled
      previous_def
    end

    def self.malloc_atomic(size : LibC::SizeT) : Void*
      @@alloc_calls += 1 if @@count_enabled
      previous_def
    end

    def self.realloc(ptr : Void*, size : LibC::SizeT) : Void*
      @@realloc_calls += 1 if @@count_enabled
      previous_def
    end
  {% end %}
end

enum Lrama::Lexer::LogosToken
  def self.measure_build
    compile_dfa
  end
end

iterations = ENV.fetch("ITERATIONS", "3").to_i
runs = ENV.fetch("RUNS", "4").to_i
search_iterations = ENV.fetch("SEARCH_ITERATIONS", "10000").to_i
raise "positive ITERATIONS and RUNS >= 4 required" unless iterations > 0 && runs >= 4
raise "positive SEARCH_ITERATIONS required" unless search_iterations > 0

puts "# allocation_counts=#{{{ flag?(:allocation_counts) }}}"
puts "phase,run,iterations,allocation_calls,reallocation_calls,gc_bytes,elapsed_ms,cpu_ms,checksum"
runs.times do |run|
  GC.collect
  bytes_before = GC.stats.total_bytes
  cpu_started = Process.times
  GC.begin_counting
  started = Time.instant
  checksum = 0_i64
  iterations.times do
    compiled = Lrama::Lexer::LogosToken.measure_build
    checksum += compiled[:dfa].states.size
    checksum += compiled[:pattern_prefix_dfas].sum(&.states.size)
  end
  elapsed = started.elapsed.total_milliseconds
  cpu_finished = Process.times
  cpu_ms = (cpu_finished.utime + cpu_finished.stime - cpu_started.utime - cpu_started.stime) * 1000
  allocs, reallocs = GC.end_counting
  bytes = GC.stats.total_bytes - bytes_before
  puts "construction,#{run},#{iterations},#{allocs},#{reallocs},#{bytes},#{elapsed},#{cpu_ms},#{checksum}"
end

compiled = Lrama::Lexer::LogosToken.measure_build
# Exact native output covers ordering, retained state payloads and transitions.
digest = Digest::SHA256.new
([compiled[:dfa]] + compiled[:pattern_prefix_dfas]).each do |dfa|
  digest.update(dfa.to_bytes_native_endian[0])
end
puts "# native_dfa_sha256=#{digest.final.hexstring}"
puts "# retained_dfa_bytes=#{compiled[:dfa].memory_usage + compiled[:pattern_prefix_dfas].sum(&.memory_usage)}"

input = Regex::Automata::Input.new("%token NUM").anchored(Regex::Automata::Anchored::Yes)
100.times { compiled[:dfa].try_search_fwd(input) }
runs.times do |run|
  GC.collect
  bytes_before = GC.stats.total_bytes
  cpu_started = Process.times
  GC.begin_counting
  checksum = 0_i64
  started = Time.instant
  search_iterations.times do
    matched = compiled[:dfa].try_search_fwd(input)
    raise "expected a lexer match" unless matched.is_a?(Regex::Automata::HalfMatch)
    checksum += matched.offset
  end
  elapsed = started.elapsed.total_milliseconds
  cpu_finished = Process.times
  cpu_ms = (cpu_finished.utime + cpu_finished.stime - cpu_started.utime - cpu_started.stime) * 1000
  allocs, reallocs = GC.end_counting
  bytes = GC.stats.total_bytes - bytes_before
  puts "search,#{run},#{search_iterations},#{allocs},#{reallocs},#{bytes},#{elapsed},#{cpu_ms},#{checksum}"
end
