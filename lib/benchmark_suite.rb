# frozen_string_literal: true

require 'json'
require 'pathname'
require 'fileutils'
require 'shellwords'
require 'etc'
require 'yaml'
require 'rbconfig'
require_relative 'benchmark_filter'
require_relative 'benchmark_runner'
require_relative 'benchmark_discovery'
require_relative 'ractor_breakdown'
require_relative 'ractor_counts'
require_relative 'windows/pinning'

# BenchmarkSuite runs a collection of benchmarks and collects their results
class BenchmarkSuite
  BENCHMARKS_DIR = "benchmarks"
  RACTOR_CATEGORY = ["ractor"].freeze
  RACTOR_ONLY_CATEGORY = ["ractor-only"].freeze
  RACTOR_HARNESS = "ractor"
  HARNESS_DIR = File.expand_path("../harness", __dir__)

  attr_reader :categories, :name_filters, :excludes, :out_path, :harness, :harness_explicit, :pre_init, :no_pinning, :force_pinning, :bench_dir

  def initialize(categories:, name_filters:, excludes: [], out_path:, harness:, harness_explicit: false, pre_init: nil, no_pinning: false, force_pinning: false)
    @categories = categories
    @name_filters = name_filters
    @excludes = excludes
    @out_path = out_path
    @harness = harness
    @harness_explicit = harness_explicit
    @pre_init = pre_init ? expand_pre_init(pre_init) : nil
    @no_pinning = no_pinning
    @force_pinning = force_pinning
    @bench_dir = BENCHMARKS_DIR
  end

  # Discovered and filtered benchmark entries, memoized.
  def benchmarks
    @benchmarks ||= discover_benchmarks
  end

  def harness_for(benchmark_name)
    benchmark_harness_for(benchmark_name)
  end

  # Run a single benchmark entry on a single executable.
  # Returns { name:, data: } on success, { name:, failure: } on error.
  def run_benchmark(entry, ruby:, ruby_description:)
    env = benchmark_env(ruby)
    caller_json_path = ENV["RESULT_JSON_PATH"]
    quiet = ENV['BENCHMARK_QUIET'] == '1'
    cmd_prefix = base_cmd(ruby_description, entry.name)
    pin_cpu = windows_pin_cpu(ruby_description, entry.name)
    benchmark_harness = benchmark_harness_for(entry.name)

    if benchmark_harness == RACTOR_HARNESS
      return run_ractor_benchmark(entry, ruby, cmd_prefix, env, benchmark_harness, caller_json_path, quiet: quiet, pin_cpu: pin_cpu)
    end

    result_json_path = caller_json_path || File.join(out_path, "temp#{Process.pid}.json")
    result = run_benchmark_process(entry.script_path, result_json_path, ruby, cmd_prefix, env, benchmark_harness, quiet: quiet, pin_cpu: pin_cpu)

    if result[:success]
      { name: entry.name, data: process_benchmark_result(result_json_path, result[:command], result, delete_file: !caller_json_path), harness: benchmark_harness }
    else
      FileUtils.rm_f(result_json_path) unless caller_json_path
      { name: entry.name, failure: result[:status].exitstatus, harness: benchmark_harness }
    end
  end

  # Run all the benchmarks and record execution times.
  # Returns [bench_data, bench_failures]
  def run(ruby:, ruby_description:)
    bench_data = {}
    bench_failures = {}

    benchmarks.each_with_index do |entry, idx|
      puts("Running benchmark \"#{entry.name}\" (#{idx+1}/#{benchmarks.length})")

      result = run_benchmark(entry, ruby: ruby, ruby_description: ruby_description)
      if result[:data]
        bench_data[entry.name] = result[:data]
      else
        bench_failures[entry.name] = result[:failure]
      end
    end

    [bench_data, bench_failures]
  end

  private

  def setup_benchmark_directories
    if @ractor_only
      @bench_dir = RACTOR_BENCHMARKS_DIR
      @ractor_bench_dir = RACTOR_BENCHMARKS_DIR
      @harness = RACTOR_HARNESS
      @categories = []
    else
      @bench_dir = BENCHMARKS_DIR
      @ractor_bench_dir = RACTOR_BENCHMARKS_DIR
    end
  end

  def run_ractor_benchmark(entry, ruby, cmd_prefix, env, benchmark_harness, caller_json_path, quiet: false, pin_cpu: nil)
    blobs_by_count = {}

    ractor_counts_for(entry.name).each do |count|
      result_json_path = File.join(out_path, "temp#{Process.pid}_r#{count}.json")
      count_env = env.merge(RactorCounts::ENV_VAR => count.to_s)
      result = run_benchmark_process(entry.script_path, result_json_path, ruby, cmd_prefix, count_env, benchmark_harness, quiet: quiet, pin_cpu: pin_cpu)

      unless result[:success]
        FileUtils.rm_f(result_json_path)
        return { name: entry.name, failure: result[:status].exitstatus, harness: benchmark_harness }
      end
      command = "#{RactorCounts::ENV_VAR}=#{count} #{result[:command]}"
      blobs_by_count[count] = process_benchmark_result(result_json_path, command, result)
    end

    data = RactorBreakdown.merge(blobs_by_count)
    if caller_json_path
      FileUtils.mkdir_p(File.dirname(caller_json_path))
      File.write(caller_json_path, JSON.pretty_generate(data))
    end
    { name: entry.name, data: data, harness: benchmark_harness }
  end

  # Scenario benchmarks have no count-0 workload. When 0 is the only count, its
  # process still runs so that the harness rejects it.
  def ractor_counts_for(benchmark_name)
    counts = RactorCounts.from_env
    benchmark_meta = benchmarks_metadata[benchmark_name] || {}
    return counts unless benchmark_meta['ractor_scenario']

    scenario_counts = counts - [0]
    scenario_counts.empty? ? counts : scenario_counts
  end

  # Clear project-level Bundler environment so benchmarks run in a clean context.
  # Benchmarks that need Bundler (e.g., railsbench) set up their own via use_gemfile.
  def run_benchmark_process(script_path, result_json_path, ruby, cmd_prefix, env, benchmark_harness, quiet: false, pin_cpu: nil)
    if defined?(Bundler)
      Bundler.with_unbundled_env do
        run_single_benchmark(script_path, result_json_path, ruby, cmd_prefix, env, benchmark_harness, quiet: quiet, pin_cpu: pin_cpu)
      end
    else
      run_single_benchmark(script_path, result_json_path, ruby, cmd_prefix, env, benchmark_harness, quiet: quiet, pin_cpu: pin_cpu)
    end
  end

  def process_benchmark_result(result_json_path, command, result, delete_file: true)
    JSON.parse(File.read(result_json_path)).tap do |json|
      json["command_line"] = command
      if result[:memory] && result[:pid] != json["pid"]
        # The runner reads the process it spawned, which is not the benchmark when a wrapper, such as a
        # .cmd file, runs the benchmark in a process of its own.
        warn "Not recording the peak memory of a process that did not run the benchmark"
      elsif result[:memory]
        json.merge!(result[:memory])
        # A caller's file gets the peaks too, as it gets maxrss from the harness on Linux.
        File.write(result_json_path, JSON.pretty_generate(json)) unless delete_file
      end
      File.unlink(result_json_path) if delete_file
    end
  end

  def discover_benchmarks
    all_entries = discover_all_benchmark_entries
    directory_map = build_directory_map(all_entries)
    filter_benchmarks(all_entries, directory_map)
  end

  def discover_all_benchmark_entries
    discovery = BenchmarkDiscovery.new(bench_dir)
    { main: discovery.discover }
  end

  def build_directory_map(all_entries)
    all_entries[:main].each_with_object({}) do |entry, map|
      map[entry.name] = entry.directory
    end
  end

  def filter_benchmarks(all_entries, directory_map)
    filter_entries(
      all_entries[:main],
      categories: categories,
      name_filters: name_filters,
      excludes: excludes,
      directory_map: directory_map
    )
  end

  def filter_entries(entries, categories:, name_filters:, excludes:, directory_map:)
    filter = BenchmarkFilter.new(
      categories: categories,
      name_filters: name_filters,
      excludes: excludes,
      metadata: benchmarks_metadata,
      directory_map: directory_map
    )
    entries.select { |entry| filter.match?(entry.name) }
  end

  def run_single_benchmark(script_path, result_json_path, ruby, cmd_prefix, env, benchmark_harness, quiet: false, pin_cpu: nil)
    # Fix for jruby/jruby#7394 in JRuby 9.4.2.0
    script_path = File.expand_path(script_path)

    # Save and restore ENV["RESULT_JSON_PATH"] to avoid polluting the environment
    # for subsequent runs (e.g., when running multiple executables)
    original_result_json_path = ENV["RESULT_JSON_PATH"]
    ENV["RESULT_JSON_PATH"] = result_json_path

    # Set up the benchmarking command
    profiler_prefix = benchmark_harness == "callgrind" ? callgrind_cmd(script_path) : []
    cmd = (cmd_prefix + profiler_prefix + [
      *ruby,
      *pre_init,
      *harness_args_for(benchmark_harness),
      script_path,
    ].compact).map(&:to_s)

    # Do the benchmarking
    result = BenchmarkRunner.check_call(cmd, env: env.merge("HARNESS" => benchmark_harness), raise_error: false, quiet: quiet, pin_cpu: pin_cpu, windows_memory: windows?)
    result[:command] = cmd.shelljoin
    result
  ensure
    if original_result_json_path
      ENV["RESULT_JSON_PATH"] = original_result_json_path
    else
      ENV.delete("RESULT_JSON_PATH")
    end
  end

  # Keep output outside benchmark directories, which may chdir during setup.
  # The child PID makes profiles unique across benchmarks and Ruby configurations.
  def callgrind_cmd(script_path)
    name = File.basename(script_path, '.rb')
    name = File.basename(File.dirname(script_path)) if name == 'benchmark'
    profile_dir = File.expand_path(out_path)
    FileUtils.mkdir_p(profile_dir)
    [
      "valgrind", "--tool=callgrind", "--instr-atstart=no",
      "--callgrind-out-file=#{File.join(profile_dir, "callgrind-#{name}.out.%p")}",
    ]
  end

  def benchmark_harness_for(benchmark_name)
    return harness if harness_explicit

    benchmark_meta = benchmarks_metadata[benchmark_name] || {}
    default = ractor_category_run? ? RACTOR_HARNESS : harness
    benchmark_meta.fetch('default_harness', default)
  end

  def benchmark_env(ruby)
    @benchmark_env_cache ||= {}
    @benchmark_env_cache[ruby] ||= compute_benchmark_env(ruby)
  end

  def compute_benchmark_env(ruby)
    # When the Ruby running this script is not the first Ruby in PATH, shell commands
    # like `bundle install` in a child process will not use the Ruby being benchmarked.
    # It overrides PATH to guarantee the commands of the benchmarked Ruby will be used.
    env = {}
    ruby_path = IO.popen([*ruby, "-e", "print RbConfig.ruby"], err: File::NULL, &:read)

    # Implementations without RbConfig (e.g. Spinel) print nothing; leave PATH alone for them.
    if !ruby_path.empty? && ruby_path != RbConfig.ruby
      env["PATH"] = "#{File.dirname(ruby_path)}#{File::PATH_SEPARATOR}#{ENV["PATH"]}"

      # chruby sets GEM_HOME and GEM_PATH in your shell. We have to unset it in the child
      # process to avoid installing gems to the version that is running run_benchmarks.rb.
      ["GEM_HOME", "GEM_PATH"].each do |var|
        env[var] = nil if ENV.key?(var)
      end
    end

    # Pass benchmark configuration env vars to subprocess.
    # These may be set after bundler loads, so they'd be lost with with_unbundled_env.
    ["WARMUP_ITRS", "MIN_BENCH_ITRS", "MIN_BENCH_TIME", "YJIT_BENCH_STATS", "ZJIT_BENCH_STATS", "RUBY_BENCH_RACTOR_GC"].each do |var|
      env[var] = ENV[var] if ENV.key?(var)
    end

    env
  end

  def benchmarks_metadata
    @benchmarks_metadata ||= YAML.load_file('benchmarks.yml')
  end

  # Check if running on Linux
  def linux?
    @linux ||= RbConfig::CONFIG['host_os'] =~ /linux/
  end

  def windows?
    @windows ||= RbConfig::CONFIG['host_os'] =~ /mswin|mingw/
  end

  # Set up the base command with CPU pinning if needed
  def base_cmd(ruby_description, benchmark_name)
    if linux?
      cmd = setarch_prefix
      cmd.concat(["taskset", "-c", "#{pinned_cpu}"]) if pin?(ruby_description, benchmark_name)
      cmd
    else
      []
    end
  end

  # Windows has no taskset, so the runner pins the benchmark process to this CPU when it spawns it.
  def windows_pin_cpu(ruby_description, benchmark_name)
    pinned_cpu if windows? && pin?(ruby_description, benchmark_name)
  end

  # Pin the process to one given core to improve caching and reduce variance on CRuby
  # and Spinel, which compiles the benchmark to a single-threaded native binary.
  # Other Rubies need to use multiple cores, e.g., for JIT threads
  def pin?(ruby_description, benchmark_name)
    (ruby_description.start_with?('ruby ') || ruby_description.start_with?('spinel ')) && should_pin?(benchmark_name)
  end

  # Up to the last two thirds of Intel CPU cores may be slow E-Cores, so avoid using them.
  def pinned_cpu
    [(Etc.nprocessors / 3) - 1, 0].max
  end

  def should_pin?(benchmark_name)
    return false if no_pinning
    return true if force_pinning
    return false if ractor_category_run? || benchmark_harness_for(benchmark_name) == RACTOR_HARNESS

    benchmark_meta = benchmarks_metadata[benchmark_name] || {}
    !benchmark_meta["no_pinning"]
  end

  def ractor_category_run?
    categories == RACTOR_CATEGORY || categories == RACTOR_ONLY_CATEGORY
  end

  # Generate setarch prefix for Linux
  def setarch_prefix
    # Disable address space randomization (for determinism)
    prefix = ["setarch", `uname -m`.strip, "-R"]

    # Abort if we don't have permission (perhaps in a docker container).
    return [] unless system(*prefix, "true", out: File::NULL, err: File::NULL)

    prefix
  end

  # If harness is 'default', use default (no -r needed)
  # Otherwise use -r to load the specific harness file with full path
  def harness_args_for(benchmark_harness)
    @harness_args ||= {}
    @harness_args[benchmark_harness] ||= if benchmark_harness == "default"
      []
    else
      ["-r", File.join(HARNESS_DIR, benchmark_harness)]
    end
  end

  # Resolve the pre_init file path into a form that can be required
  def expand_pre_init(path)
    path = Pathname.new(path)

    unless path.exist?
      puts "--with-pre-init called with non-existent file!"
      exit(-1)
    end

    if path.directory?
      puts "--with-pre-init called with a directory, please pass a .rb file"
      exit(-1)
    end

    library_name = path.basename(path.extname)
    load_path = path.parent.expand_path

    [
      "-I", load_path,
      "-r", library_name
    ]
  end
end
