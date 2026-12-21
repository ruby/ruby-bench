# frozen_string_literal: true

require 'csv'
require 'json'
require 'rbconfig'
require 'shellwords'
require_relative 'table_formatter'
require_relative 'windows/pinning'
require_relative 'windows/memory'

# Extracted helper methods from run_benchmarks.rb for testing
module BenchmarkRunner
  class << self
    # Return the ruby-bench commit like `ruby -v` shows its revision: "2026-11-20 c54da6e016",
    # using the committer date in UTC and a 10-character sha.
    def ruby_bench_revision(dir = File.expand_path('..', __dir__))
      timestamp, sha = IO.popen(['git', '-C', dir, 'log', '-1', '--format=%ct %H'], err: File::NULL, &:read).split
      return 'unknown' unless $?.success? && sha

      revision = "#{Time.at(Integer(timestamp)).utc.strftime('%Y-%m-%d')} #{sha[0, 10]}"
      clean = system('git', '-C', dir, 'diff', '--quiet', 'HEAD', out: File::NULL, err: File::NULL)
      clean ? revision : "#{revision}-dirty"
    rescue SystemCallError
      'unknown'
    end

    # Determine output path - either use the override or find a free file number
    def output_path(out_path_dir, out_override: nil)
      if out_override
        out_override
      else
        # If no out path is specified, find a free file index for the output files
        file_no = free_file_no(out_path_dir)
        File.join(out_path_dir, "output_%03d" % file_no)
      end
    end

    # Write benchmark data to JSON file
    def write_json(output_path, ruby_descriptions, bench_data)
      out_json_path = "#{output_path}.json"
      out_data = {
        metadata: ruby_descriptions,
        raw_data: bench_data,
      }
      File.write(out_json_path, JSON.generate(out_data))
      out_json_path
    end

    # Write benchmark results to CSV file
    def write_csv(output_path, ruby_descriptions, table)
      out_csv_path = "#{output_path}.csv"

      CSV.open(out_csv_path, "wb") do |csv|
        ruby_descriptions.each do |key, value|
          csv << [key, value]
        end
        csv << []
        table.each do |row|
          csv << row
        end
      end

      out_csv_path
    end

    # Build output text string with metadata, table, and legend
    def build_output_text(ruby_descriptions, table, format, bench_failures, include_rss: false, include_gc: false, include_pvalue: false, gc_tables: nil, memory_tables: nil, sections: nil, ruby_bench_revision: nil)
      base_name, *other_names = ruby_descriptions.keys

      output_str = +""

      output_str << "ruby-bench: #{ruby_bench_revision}\n" if ruby_bench_revision
      ruby_descriptions.each do |key, value|
        output_str << "#{key}: #{value}\n"
      end

      output_str << "\n"
      sections ||= [{ table: table, format: format, failures: bench_failures, include_gc: include_gc, gc_tables: gc_tables, memory_tables: memory_tables }]
      has_gc_summary = sections.any? { |section| section[:include_gc] && section[:gc_tables] }
      has_memory_summary = sections.any? { |section| section[:memory_tables] }
      sections.each do |section|
        title = section[:title]
        output_str << "#{title}:\n" if title
        output_str << TableFormatter.new(section[:table], section[:format], section.fetch(:failures, {})).to_s + "\n"

        append_tables(output_str, section[:gc_tables], title) if section[:include_gc]
        append_tables(output_str, section[:memory_tables], title)
      end

      unless other_names.empty?
        output_str << "Legend:\n"
        other_names.each do |name|
          output_str << "- #{name} 1st itr: ratio of #{base_name}/#{name} time for the first iteration.\n"
          output_str << "- #{base_name}/#{name}: ratio of #{base_name}/#{name} time. Higher is better for #{name}. Above 1 represents a speedup.\n"
          if include_rss
            output_str << "- RSS #{base_name}/#{name}: ratio of #{base_name}/#{name} RSS. Higher is better for #{name}. Above 1 means lower memory usage.\n"
          end
        end
        if has_gc_summary
          output_str << "- GC time ratios are #{base_name}/comparison; above 1 means the comparison spent less GC time.\n"
          output_str << "- gc/iter, mark/iter, and sweep/iter compare total GC (or phase) time per benchmark iteration, so they include both per-GC cost and GC frequency changes.\n"
          output_str << "- gc/GC, mark/GC, and sweep/GC divide average GC (or phase) time by the same run's GCs/iter count; they are not complete per-cycle attribution of process-wide GC.\n"
          if sections.any? { |section| Array(section[:gc_tables]).any? { |gc_table| gc_table[:rows].first.include?('mark/minor') } }
            output_str << "- mark/minor and mark/major compare the marking time of one minor or one major collection (GC::Profiler records, Ruby 4.1+), averaged per iteration. A change to root marking shows here even when a major GC lands in a different iteration; changes in how many objects are young or remembered move them too, so read them with GC counts.\n"
          end
          output_str << "- GC counts show #{base_name} → comparison values, not ratios. Rows with no GC activity are omitted.\n"
        end
        if has_memory_summary
          output_str << "- Scenario memory shows #{base_name} → comparison values, not ratios. Lower is better.\n"
        end
        if include_pvalue
          output_str << "- ***: p < 0.001, **: p < 0.01, *: p < 0.05 (Welch's t-test)\n"
        end
      end
      gc_headers = sections.flat_map { |section| Array(section[:gc_tables]).flat_map { |gc_table| gc_table[:rows].first } }
      if gc_headers.include?('compacts*')
        output_str << "GC metric notes:\n"
        output_str << "- compacts*: the main Ractor's GC.stat(:compact_count) delta per iteration. Every global compacting cycle increments compact_count in every object space. Do not sum it across workers.#{other_names.empty? ? '' : " Comparison tables show #{base_name} → comparison values."}\n"
      end

      ractor_gc_sections = sections.select { |section| section[:gc_scope] == 'ractor-local-workload' && section[:gc_tables] }
      unless ractor_gc_sections.empty?
        modes = ractor_gc_sections.flat_map { |section| section.fetch(:ractor_gc_modes, []) }
        worker_mode = modes.include?(:worker)
        output_str << "Ractor GC scope note:\n"
        scope_columns = +"- Tables marked worker sum add Ractor-local counters and GC times across the sampled workers of each iteration"
        scope_columns << (worker_mode ? "; the main Ractor performs the count-0 workload of per-worker benchmarks." : ".")
        scope_columns << " GC ms/worker divides each iteration's worker-sum GC time by its sampled worker count, then averages." if other_names.empty?
        output_str << "#{scope_columns} Controller snapshots and per-worker heap detail are in the JSON output, not these tables.\n"
        output_str << "- Ruby's Ractor-retirement GC (after a worker's stack is torn down) is not sampled."
        output_str << " Ractors created by the workload of a per-worker benchmark are not sampled." if worker_mode
        output_str << "\n"
        if modes.include?(:scenario)
          output_str << "- Scenario benchmarks sample only the worker Ractors whose bodies the scenario wraps in measure_worker_gc; other Ractors that a scenario spawns are not sampled. Main-Ractor allocation during the scenario and the retention-measurement GCs are not in the worker sums; gc_controller_samples in the JSON output cover the main Ractor during the scenario.\n"
        end
        output_str << "- GC time is CPU-time accounting, not elapsed pause time; summed across Ractors it can exceed wall time.\n"
        output_str << "- Per-GC ratios divide by recorded GC counts, not complete process-wide GC cycles. Phase times are integer milliseconds; total GC time is kept at nanosecond resolution in the raw worker samples.\n"
      end

      unless sections.flat_map { |section| Array(section[:memory_tables]) }.empty?
        output_str << "Scenario memory note:\n"
        MEMORY_NOTES.each { |note| output_str << "#{note}\n" }
      end

      output_str
    end

    # Scenario memory notes go next to the Ractor GC notes, since both describe
    # what the extra tables of a Ractor run do and do not cover.
    MEMORY_NOTES = [
      "- retained med and retained mean are the median and the mean over trials of the RSS after a full GC and a malloc_trim(0) (where libc has one) at the end of the scenario, minus the process RSS before its first trial. They count whatever the scenario left resident, not only the worker Ractors' memory. With RACTOR_MEM_KEEPALIVE=1, an idle Ractor stays alive for the whole run, so the process never returns to single-Ractor mode and the settling GC is the one a multi-Ractor process would run.",
      "- peak: the highest RSS any trial reached during the scenario block, sampled every RACTOR_MEM_PEAK_SAMPLE_INTERVAL (default 5ms), so a spike between samples can be missed.",
      "- Each Ractor count runs in its own process, so its rows share one baseline across that count's trials.",
    ].freeze

    # Render a graph from JSON benchmark data
    def render_graph(json_path)
      png_path = json_path.sub(/\.json$/, '.png')
      require_relative 'graph_renderer'
      GraphRenderer.render(json_path, png_path)
    end

    # Checked system - error or return info if the command fails.
    # An Array command with arguments runs without a shell, so Shellwords escapes never reach the program.
    # pin_cpu pins the command to a CPU on Windows, where there is no taskset to put in the command.
    # windows_memory puts the peak memory of the command in result[:memory], and its PID in result[:pid], on Windows.
    def check_call(command, env: {}, raise_error: true, quiet: ENV['BENCHMARK_QUIET'] == '1', pin_cpu: nil, windows_memory: false)
      command_str = command.is_a?(Array) ? command.shelljoin : command
      puts("+ #{command_str}") unless quiet

      result = {}

      options = quiet ? { out: File::NULL, err: File::NULL } : {}
      result[:success] = if pin_cpu || windows_memory
        process = nil
        success = Windows::Pinning.system(pin_cpu, env, *command, **options) do |pid|
          result[:pid] = pid
          process = Windows::Memory.open(pid) if windows_memory
        end
        result[:memory] = Windows::Memory.peaks(process) if process
        success
      else
        system(env, *command, **options)
      end
      result[:status] = $?

      unless result[:success]
        puts "Command #{command_str.inspect} failed with exit code #{result[:status].exitstatus} in directory #{Dir.pwd}" unless quiet
        raise RuntimeError.new if raise_error
      end

      result
    end

    private

    # Render the extra per-section tables (GC, scenario memory) below a section.
    def append_tables(output_str, tables, title)
      Array(tables).each do |extra_table|
        qualifiers = [extra_table[:scope], title].compact
        output_str << extra_table[:name]
        output_str << " (#{qualifiers.join(', ')})" unless qualifiers.empty?
        output_str << ":\n"
        output_str << TableFormatter.new(extra_table[:rows], Array.new(extra_table[:rows].first.size, "%s"), {}).to_s
        output_str << "Hidden columns (zero or N/A in every row): #{extra_table[:hidden].join(', ')}\n" unless extra_table[:hidden].empty?
        output_str << "\n"
      end
    end

    def free_file_no(directory)
      (1..).each do |file_no|
        out_path = File.join(directory, "output_%03d.csv" % file_no)
        return file_no unless File.exist?(out_path)
      end
    end
  end
end
