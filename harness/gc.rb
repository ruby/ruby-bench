require_relative "../lib/harness"
require_relative "../lib/gc_stats"

WARMUP_ITRS = Integer(ENV.fetch('WARMUP_ITRS', 15))
MIN_BENCH_ITRS = Integer(ENV.fetch('MIN_BENCH_ITRS', 10))
MIN_BENCH_TIME = Integer(ENV.fetch('MIN_BENCH_TIME', 10))

puts RUBY_DESCRIPTION

def realtime
  r0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  yield
  Process.clock_gettime(Process::CLOCK_MONOTONIC) - r0
end


def run_benchmark(_num_itrs_hint, **, &block)
  times = []
  rss_samples = []
  marking_times = []
  sweeping_times = []
  gc_counts = []
  major_counts = []
  minor_counts = []
  global_counts = []
  gc_heap_deltas = []
  gc_total_time_ns = []
  minor_marking_times = []
  major_marking_times = []
  total_time = 0
  num_itrs = 0

  has_marking = GC.stat.key?(:marking_time)
  has_sweeping = GC.stat.key?(:sweeping_time)
  has_global_gc = GCStats.stat_available?(:global_gc_invocation_count)
  has_records = GCStats.collection_records_supported?
  if has_records
    profiler_was_enabled = GC::Profiler.enabled?
    GC::Profiler.enable unless profiler_was_enabled
    record_seq = GC::Profiler.raw_data(limit: 1).last&.fetch(:GC_SEQUENCE)
  end

  header = "itr:   time"
  header << "   marking" if has_marking
  header << "  sweeping" if has_sweeping
  header << "  gc_count"
  header << "     major"
  header << "     minor"
  header << "    global" if has_global_gc
  header << "  maj/min"
  puts header

  begin
    gc_before = GCStats.snapshot

    time = realtime(&block)
    num_itrs += 1

    sample = GCStats.delta(gc_before, GCStats.snapshot)

    time_ms = (1000 * time).to_i
    mark_delta = has_marking ? sample["gc_marking_time"] : 0
    sweep_delta = has_sweeping ? sample["gc_sweeping_time"] : 0
    count_delta = sample["gc_count"]
    major_delta = sample["gc_major_count"]
    minor_delta = sample["gc_minor_count"]
    global_delta = sample["gc_global_count"]
    ratio_str = minor_delta > 0 ? "%.2f" % (major_delta.to_f / minor_delta) : "-"

    itr_str = "%4s %6s" % ["##{num_itrs}:", "#{time_ms}ms"]
    itr_str << "%8.1fms" % mark_delta if has_marking
    itr_str << "%8.1fms" % sweep_delta if has_sweeping
    itr_str << " %9d" % count_delta
    itr_str << " %9d" % major_delta
    itr_str << " %9d" % minor_delta
    itr_str << " %9d" % global_delta if has_global_gc
    itr_str << "%9s" % ratio_str
    puts itr_str

    times << time
    rss_samples << get_rss
    marking_times << mark_delta
    sweeping_times << sweep_delta
    gc_counts << count_delta
    major_counts << major_delta
    minor_counts << minor_delta
    global_counts << global_delta if has_global_gc
    gc_heap_deltas << sample["gc_stat_heap_delta"]
    gc_total_time_ns << sample["gc_total_time_ns"]
    total_time += time

    if has_records
      minor_ms, major_ms, record_seq = GCStats.marking_times_since(record_seq)
      # A global GC's record has no major_by even when it marks fully.
      minor_ms = major_ms = nil if global_delta.to_i > 0
      minor_marking_times << minor_ms
      major_marking_times << major_ms
    end
  end until num_itrs >= WARMUP_ITRS + MIN_BENCH_ITRS and total_time >= MIN_BENCH_TIME

  warmup_range = 0...WARMUP_ITRS
  bench_range = WARMUP_ITRS..-1

  extra = {}
  rss_bench = (rss_samples[bench_range] || []).compact
  extra["rss_samples"] = rss_bench unless rss_bench.empty?
  extra["gc_marking_time_warmup"] = marking_times[warmup_range]
  extra["gc_marking_time_bench"] = marking_times[bench_range]
  extra["gc_sweeping_time_warmup"] = sweeping_times[warmup_range]
  extra["gc_sweeping_time_bench"] = sweeping_times[bench_range]
  extra["gc_count_warmup"] = gc_counts[warmup_range]
  extra["gc_count_bench"] = gc_counts[bench_range]
  extra["gc_major_count_warmup"] = major_counts[warmup_range]
  extra["gc_major_count_bench"] = major_counts[bench_range]
  extra["gc_minor_count_warmup"] = minor_counts[warmup_range]
  extra["gc_minor_count_bench"] = minor_counts[bench_range]
  if has_global_gc
    extra["gc_global_count_warmup"] = global_counts[warmup_range]
    extra["gc_global_count_bench"] = global_counts[bench_range]
  end
  extra["gc_stat_heap_deltas"] = gc_heap_deltas[bench_range]
  if gc_total_time_ns.all?(Numeric)
    gc_total_time_ms = gc_total_time_ns.map { |ns| ns / 1_000_000.0 }
    extra["gc_total_time_warmup"] = gc_total_time_ms[warmup_range]
    extra["gc_total_time_bench"] = gc_total_time_ms[bench_range]
  end

  if has_records
    GC::Profiler.disable unless profiler_was_enabled
    extra["gc_minor_marking_times_bench"] = minor_marking_times[bench_range]
    extra["gc_major_marking_times_bench"] = major_marking_times[bench_range]
  end

  # Snapshot heap utilisation after benchmark
  if GC.respond_to?(:stat_heap)
    GC.start(full_mark: true)
    heap_snapshot = GC.stat_heap
    extra["gc_heap_final"] = heap_snapshot.transform_values { |v| v.is_a?(Hash) ? v.dup : v }
  end

  return_results(times[warmup_range], times[bench_range], **extra)

  non_warmups = times[bench_range]
  if non_warmups.size > 1
    non_warmups_ms = ((non_warmups.sum / non_warmups.size) * 1000.0).to_i
    puts "Average of last #{non_warmups.size}, non-warmup iters: #{non_warmups_ms}ms"

    if has_marking
      mark_bench = marking_times[bench_range]
      avg_mark = mark_bench.sum / mark_bench.size
      puts "Average marking time: %.1fms" % avg_mark
    end

    if has_sweeping
      sweep_bench = sweeping_times[bench_range]
      avg_sweep = sweep_bench.sum / sweep_bench.size
      puts "Average sweeping time: %.1fms" % avg_sweep
    end
  end

  # Print heap utilisation table
  if heap_snapshot
    page_size = defined?(GC::INTERNAL_CONSTANTS) ? GC::INTERNAL_CONSTANTS[:HEAP_PAGE_SIZE] : nil

    puts "\nHeap utilisation (after full GC):"
    header = "heap  slot_size  eden_slots  live_slots  free_slots  eden_pages  live_pct  mem_KiB"
    puts header

    heap_snapshot.each do |idx, stats|
      slot_size = stats[:slot_size] || 0
      eden_slots = stats[:heap_eden_slots] || 0
      live_slots = stats[:heap_live_slots] || 0
      free_slots = stats[:heap_free_slots] || 0
      eden_pages = stats[:heap_eden_pages] || 0
      live_pct = eden_slots > 0 ? (live_slots * 100.0 / eden_slots) : 0.0
      mem_kib = page_size ? (eden_pages * page_size / 1024.0) : 0.0

      puts "%4d  %9d  %10d  %10d  %10d  %11d  %7.1f%%  %7.1f" % [
        idx, slot_size, eden_slots, live_slots, free_slots, eden_pages, live_pct, mem_kib
      ]
    end
  end
end
