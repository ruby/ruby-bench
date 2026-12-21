require_relative 'test_helper'
require_relative '../lib/benchmark_suite'
require 'tempfile'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'yaml'

describe BenchmarkSuite do
  before do
    ENV.delete('RESULT_JSON_PATH')
    @original_dir = Dir.pwd
    @temp_dir = Dir.mktmpdir
    Dir.chdir(@temp_dir)

    # Create mock benchmarks directory structure
    FileUtils.mkdir_p('benchmarks')

    # Create a simple benchmark file
    File.write('benchmarks/simple.rb', <<~RUBY)
      require 'json'
      result = {
        'warmup' => [0.001],
        'bench' => [0.001, 0.0009, 0.0011],
        'rss' => 10485760
      }
      File.write(ENV['RESULT_JSON_PATH'], JSON.generate(result))
    RUBY

    # Create benchmarks metadata
    @metadata = {
      'simple' => { 'category' => 'micro' },
      'fib' => { 'category' => 'micro' }
    }
    File.write('benchmarks.yml', YAML.dump(@metadata))

    @out_path = File.join(@temp_dir, 'output')
    FileUtils.mkdir_p(@out_path)
  end

  after do
    ENV.delete('RESULT_JSON_PATH')
    Dir.chdir(@original_dir)
    FileUtils.rm_rf(@temp_dir)
  end

  describe '#initialize' do
    it 'sets all required attributes' do
      suite = BenchmarkSuite.new(
        categories: ['micro'],
        name_filters: [],
        out_path: @out_path,
        harness: 'default'
      )

      assert_equal ['micro'], suite.categories
      assert_equal [], suite.name_filters
      assert_equal @out_path, suite.out_path
      assert_equal 'default', suite.harness
      assert_nil suite.pre_init
      assert_equal false, suite.no_pinning
    end

    it 'accepts optional parameters' do
      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: [],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      assert_equal true, suite.no_pinning
    end

    it 'sets bench_dir to BENCHMARKS_DIR' do
      suite = BenchmarkSuite.new(
        categories: ['micro'],
        name_filters: [],
        out_path: @out_path,
        harness: 'default'
      )

      assert_equal 'benchmarks', suite.bench_dir
      assert_equal 'default', suite.harness
      assert_equal ['micro'], suite.categories
    end

    it 'keeps bench_dir as BENCHMARKS_DIR when ractor category is used' do
      suite = BenchmarkSuite.new(
        categories: ['ractor'],
        name_filters: [],
        out_path: @out_path,
        harness: 'default'
      )

      assert_equal 'benchmarks', suite.bench_dir
      assert_equal 'default', suite.harness
      assert_equal ['ractor'], suite.categories
    end

    it 'tracks harness_explicit flag' do
      suite_explicit = BenchmarkSuite.new(
        categories: [],
        name_filters: [],
        out_path: @out_path,
        harness: 'custom-harness',
        harness_explicit: true
      )
      assert_equal true, suite_explicit.harness_explicit

      suite_auto = BenchmarkSuite.new(
        categories: [],
        name_filters: [],
        out_path: @out_path,
        harness: 'ractor'
      )
      assert_equal false, suite_auto.harness_explicit
    end
  end

  describe '#benchmark_harness_for' do
    before do
      @metadata_with_harness = {
        'simple' => { 'category' => 'micro' },
        'custom_harness_bench' => { 'category' => 'other', 'default_harness' => 'default' }
      }
      File.write('benchmarks.yml', YAML.dump(@metadata_with_harness))
    end

    it 'returns default_harness when set and harness not explicit' do
      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: [],
        out_path: @out_path,
        harness: 'ractor',
        harness_explicit: false
      )

      assert_equal 'default', suite.send(:benchmark_harness_for, 'custom_harness_bench')
      assert_equal 'ractor', suite.send(:benchmark_harness_for, 'simple')
    end

    it 'ignores default_harness when harness is explicit' do
      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: [],
        out_path: @out_path,
        harness: 'custom-harness',
        harness_explicit: true
      )

      assert_equal 'custom-harness', suite.send(:benchmark_harness_for, 'custom_harness_bench')
      assert_equal 'custom-harness', suite.send(:benchmark_harness_for, 'simple')
    end
  end

  describe '#ractor_category_run?' do
    it 'returns true for ractor category' do
      suite = BenchmarkSuite.new(
        categories: ['ractor'],
        name_filters: [],
        out_path: @out_path,
        harness: 'ractor'
      )

      assert_equal true, suite.send(:ractor_category_run?)
    end

    it 'returns false for other categories' do
      suite = BenchmarkSuite.new(
        categories: ['micro'],
        name_filters: [],
        out_path: @out_path,
        harness: 'default'
      )

      assert_equal false, suite.send(:ractor_category_run?)
    end
  end

  describe '#base_cmd' do
    def base_cmd_for(ruby_description, benchmark_name: 'simple', harness: 'default', harness_explicit: false, force_pinning: false)
      suite = BenchmarkSuite.new(
        categories: ['micro'],
        name_filters: [],
        out_path: @out_path,
        harness: harness,
        harness_explicit: harness_explicit,
        force_pinning: force_pinning
      )
      suite.stub :linux?, true do
        suite.stub :setarch_prefix, [] do
          suite.send(:base_cmd, ruby_description, benchmark_name)
        end
      end
    end

    it 'pins CRuby and Spinel to one core' do
      assert_includes base_cmd_for('ruby 4.0.7 (2026-09-15 revision 229531a6cf) +ZJIT [x86_64-linux]'), 'taskset'
      assert_includes base_cmd_for('spinel 2026.09.12+3194 (0949a47fb) [gcc 13.3.0 (cc)]'), 'taskset'
    end

    it 'does not pin other Rubies, which use multiple cores' do
      refute_includes base_cmd_for('jruby 10.1.1.0 (3.4.5) 2025-08-27 OpenJDK 64-Bit Server VM [x86_64-linux]'), 'taskset'
      refute_includes base_cmd_for('truffleruby 34.0.1 [x86_64-linux]'), 'taskset'
    end

    it 'does not pin when the Ractor harness is selected explicitly' do
      refute_includes base_cmd_for('ruby 4.0.7 (2026-09-15 revision 229531a6cf) +ZJIT [x86_64-linux]', harness: 'ractor', harness_explicit: true), 'taskset'
    end

    it 'does not pin a benchmark whose default harness is the Ractor harness' do
      File.write('benchmarks.yml', YAML.dump(@metadata.merge('ractor_bench' => { 'category' => 'micro', 'default_harness' => 'ractor' })))
      refute_includes base_cmd_for('ruby 4.0.7 (2026-09-15 revision 229531a6cf) +ZJIT [x86_64-linux]', benchmark_name: 'ractor_bench'), 'taskset'
    end

    it 'pins a Ractor-default benchmark when another harness is selected explicitly' do
      File.write('benchmarks.yml', YAML.dump(@metadata.merge('ractor_bench' => { 'category' => 'micro', 'default_harness' => 'ractor' })))
      assert_includes base_cmd_for('ruby 4.0.7 (2026-09-15 revision 229531a6cf) +ZJIT [x86_64-linux]', benchmark_name: 'ractor_bench', harness_explicit: true), 'taskset'
    end

    it 'pins the Ractor harness when pinning is forced' do
      assert_includes base_cmd_for('ruby 4.0.7 (2026-09-15 revision 229531a6cf) +ZJIT [x86_64-linux]', harness: 'ractor', harness_explicit: true, force_pinning: true), 'taskset'
    end
  end

  describe '#run' do
    it 'returns bench_data and bench_failures as a tuple' do
      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['simple'],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      result = nil
      capture_io do
        result = suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert_instance_of Array, result
      assert_equal 2, result.length

      bench_data, bench_failures = result
      assert_instance_of Hash, bench_data
      assert_instance_of Hash, bench_failures
    end

    it 'runs matching benchmarks and collects results' do
      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['simple'],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      bench_data, bench_failures = nil
      capture_io do
        bench_data, bench_failures = suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert_includes bench_data, 'simple'
      assert_includes bench_data['simple'], 'warmup'
      assert_includes bench_data['simple'], 'bench'
      assert_includes bench_data['simple'], 'rss'
      assert_includes bench_data['simple'], 'command_line'

      assert_empty bench_failures
    end

    it 'prints progress messages while running' do
      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['simple'],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      output = capture_io do
        suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert_includes output[0], 'Running benchmark "simple"'
    end

    it 'records failures when benchmark script fails' do
      # Create a failing benchmark
      File.write('benchmarks/failing.rb', <<~RUBY)
        exit(1)
      RUBY

      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['failing'],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      bench_data, bench_failures = nil
      capture_io do
        bench_data, bench_failures = suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert_empty bench_data
      assert_includes bench_failures, 'failing'
      assert_equal 1, bench_failures['failing']
    end

    it 'handles benchmarks in subdirectories' do
      # Create a benchmark in a subdirectory
      FileUtils.mkdir_p('benchmarks/subdir')
      File.write('benchmarks/subdir/benchmark.rb', <<~RUBY)
        require 'json'
        result = {
          'warmup' => [0.001],
          'bench' => [0.001],
          'rss' => 10485760
        }
        File.write(ENV['RESULT_JSON_PATH'], JSON.generate(result))
      RUBY

      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['subdir'],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      bench_data, bench_failures = nil
      capture_io do
        bench_data, bench_failures = suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert_includes bench_data, 'subdir'
      assert_empty bench_failures
    end

    it 'handles ractor category with ractor benchmarks' do
      skip 'target Ruby has no Ractor' unless defined?(Ractor)
      # Create a ractor benchmark
      File.write('benchmarks/ractor_test.rb', <<~RUBY)
        require 'json'
        result = {
          'warmup' => [0.001],
          'bench' => [0.001],
          'rss' => 10485760
        }
        File.write(ENV['RESULT_JSON_PATH'], JSON.generate(result))
      RUBY

      metadata = {
        'ractor_test' => { 'category' => 'other', 'ractor' => true },
        'simple' => { 'category' => 'micro' }
      }
      File.write('benchmarks.yml', YAML.dump(metadata))

      suite = BenchmarkSuite.new(
        categories: ['ractor'],
        name_filters: [],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      bench_data, bench_failures = nil
      capture_io do
        bench_data, bench_failures = suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      # Should only include ractor benchmarks when ractor category specified
      assert_includes bench_data, 'ractor_test'
      refute_includes bench_data, 'simple'
      assert_empty bench_failures
    end

    it 'runs each Ractor count in its own process and merges the results' do
      skip 'target Ruby has no Ractor' unless defined?(Ractor)
      File.write('benchmarks/per_count.rb', <<~RUBY)
        require 'json'
        count = ENV.fetch('RUBY_BENCH_RACTORS')
        result = {
          'warmup' => [],
          'bench' => [count.to_f],
          'bench_by_ractors' => { count => [count.to_f] },
          'rss' => (count.to_i + 1) * 1000,
          'pid' => Process.pid
        }
        File.write(ENV['RESULT_JSON_PATH'], JSON.generate(result))
      RUBY
      File.write('benchmarks.yml', YAML.dump('per_count' => { 'category' => 'other', 'ractor' => true }))

      custom_json_path = File.join(@out_path, 'nested', 'custom_result.json')
      ENV['RESULT_JSON_PATH'] = custom_json_path
      ENV['RUBY_BENCH_RACTORS'] = '0,2,1'
      suite = BenchmarkSuite.new(categories: ['ractor'], name_filters: [], out_path: @out_path, harness: 'default', no_pinning: true)

      bench_data, bench_failures = nil
      capture_io do
        bench_data, bench_failures = suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert_empty bench_failures
      data = bench_data['per_count']
      assert_equal({ '0' => [0.0], '1' => [1.0], '2' => [2.0] }, data['bench_by_ractors'])
      pids = data['results_by_ractors'].values.map { |process| process['pid'] }
      assert_equal 3, pids.uniq.size
      refute data.key?('rss')
      assert_equal 1000, data['results_by_ractors']['0']['rss']
      assert_match(/\ARUBY_BENCH_RACTORS=1 /, data['results_by_ractors']['1']['command_line'])
      assert_equal data, JSON.parse(File.read(custom_json_path))
      assert_empty Dir.glob(File.join(@out_path, 'temp*.json'))
    ensure
      ENV.delete('RUBY_BENCH_RACTORS')
    end

    it 'reports a Ractor benchmark as failed when one count fails' do
      skip 'target Ruby has no Ractor' unless defined?(Ractor)
      File.write('benchmarks/fails_at_two.rb', <<~RUBY)
        require 'json'
        count = ENV.fetch('RUBY_BENCH_RACTORS')
        exit(3) if count == '2'
        File.write(ENV['RESULT_JSON_PATH'], JSON.generate('warmup' => [], 'bench' => [1.0], 'rss' => 1))
      RUBY
      File.write('benchmarks.yml', YAML.dump('fails_at_two' => { 'category' => 'other', 'ractor' => true }))

      ENV['RUBY_BENCH_RACTORS'] = '0,2,4'
      suite = BenchmarkSuite.new(categories: ['ractor'], name_filters: [], out_path: @out_path, harness: 'default', no_pinning: true)

      bench_data, bench_failures = nil
      capture_io do
        bench_data, bench_failures = suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert_empty bench_data
      assert_equal 3, bench_failures['fails_at_two']
      assert_empty Dir.glob(File.join(@out_path, 'temp*.json'))
    ensure
      ENV.delete('RUBY_BENCH_RACTORS')
    end

    it 'skips count 0 for a scenario benchmark unless it is the only count' do
      skip 'target Ruby has no Ractor' unless defined?(Ractor)
      File.write('benchmarks/scenario.rb', <<~RUBY)
        require 'json'
        count = ENV.fetch('RUBY_BENCH_RACTORS')
        exit(3) if count == '0'
        File.write(ENV['RESULT_JSON_PATH'], JSON.generate('warmup' => [], 'bench' => [count.to_f], 'rss' => 1))
      RUBY
      File.write('benchmarks.yml', YAML.dump('scenario' => { 'category' => 'other', 'ractor' => true, 'ractor_scenario' => true }))
      suite = BenchmarkSuite.new(categories: ['ractor'], name_filters: [], out_path: @out_path, harness: 'default', no_pinning: true)

      ENV['RUBY_BENCH_RACTORS'] = '0,1,2'
      bench_data, bench_failures = nil
      capture_io do
        bench_data, bench_failures = suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert_empty bench_failures
      assert_equal({ '1' => [1.0], '2' => [2.0] }, bench_data['scenario']['bench_by_ractors'])

      ENV['RUBY_BENCH_RACTORS'] = '0'
      capture_io do
        bench_data, bench_failures = suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert_empty bench_data
      assert_equal 3, bench_failures['scenario']
    ensure
      ENV.delete('RUBY_BENCH_RACTORS')
    end

    it 'expands pre_init when provided' do
      # Create a pre_init file
      pre_init_file = File.join(@temp_dir, 'pre_init.rb')
      File.write(pre_init_file, "# Pre-initialization code\n")

      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['simple'],
        out_path: @out_path,
        harness: 'default',
        pre_init: pre_init_file,
        no_pinning: true
      )

      assert_instance_of Array, suite.pre_init
      assert_equal 4, suite.pre_init.length
      assert_equal '-I', suite.pre_init[0]
      assert_equal @temp_dir, suite.pre_init[1].to_s
      assert_equal '-r', suite.pre_init[2]
      assert_equal 'pre_init', suite.pre_init[3].to_s
    end

    it 'handles pre_init with different file extensions' do
      # Create a pre_init file with a different name
      pre_init_file = File.join(@temp_dir, 'my_config.rb')
      File.write(pre_init_file, "# Config code\n")

      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['simple'],
        out_path: @out_path,
        harness: 'default',
        pre_init: pre_init_file,
        no_pinning: true
      )

      # Should extract filename without extension
      assert_equal 'my_config', suite.pre_init[3].to_s
    end

    it 'handles pre_init in nested directories' do
      # Create a pre_init file in nested directory
      subdir = File.join(@temp_dir, 'config', 'initializers')
      FileUtils.mkdir_p(subdir)
      pre_init_file = File.join(subdir, 'setup.rb')
      File.write(pre_init_file, "# Setup code\n")

      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['simple'],
        out_path: @out_path,
        harness: 'default',
        pre_init: pre_init_file,
        no_pinning: true
      )

      # Should use the nested directory as load path
      assert_equal subdir, suite.pre_init[1].to_s
      assert_equal 'setup', suite.pre_init[3].to_s
    end

    it 'runs pre_init before the Ractor harness freezes main' do
      skip 'target Ruby has no Ractor' unless defined?(Ractor)
      pre_init_file = File.join(@temp_dir, 'pre_init.rb')
      File.write(pre_init_file, "@pre_init_ran = true\n")
      File.write('benchmarks/ractor_pre_init.rb', <<~RUBY)
        require 'json'
        File.write(ENV['RESULT_JSON_PATH'], JSON.generate('warmup' => [], 'bench' => [1.0], 'pre_init_ran' => @pre_init_ran))
      RUBY
      File.write('benchmarks.yml', YAML.dump('ractor_pre_init' => { 'category' => 'other', 'ractor' => true, 'default_harness' => 'ractor' }))
      suite = BenchmarkSuite.new(categories: ['ractor'], name_filters: [], out_path: @out_path, harness: 'default', pre_init: pre_init_file, no_pinning: true)

      ENV['RUBY_BENCH_RACTORS'] = '1'
      bench_data, bench_failures = nil
      capture_io do
        bench_data, bench_failures = suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert_empty bench_failures
      assert_equal true, bench_data['ractor_pre_init']['pre_init_ran']
    ensure
      ENV.delete('RUBY_BENCH_RACTORS')
    end

    it 'exits when pre_init file does not exist' do
      output = capture_io do
        assert_raises(SystemExit) do
          BenchmarkSuite.new(
            categories: [],
            name_filters: ['simple'],
            out_path: @out_path,
            harness: 'default',
            pre_init: '/nonexistent/file.rb',
            no_pinning: true
          )
        end
      end
      assert_includes output[0], '--with-pre-init called with non-existent file!'
    end

    it 'exits when pre_init path is a directory' do
      output = capture_io do
        assert_raises(SystemExit) do
          BenchmarkSuite.new(
            categories: [],
            name_filters: ['simple'],
            out_path: @out_path,
            harness: 'default',
            pre_init: @temp_dir,
            no_pinning: true
          )
        end
      end
      assert_includes output[0], '--with-pre-init called with a directory'
    end

    it 'stores command_line in benchmark results' do
      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['simple'],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      bench_data, _ = nil
      capture_io do
        bench_data, _ = suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert_includes bench_data['simple'], 'command_line'
      assert_instance_of String, bench_data['simple']['command_line']
      assert_includes bench_data['simple']['command_line'], 'simple.rb'
    end

    it 'cleans up temporary JSON files after successful run' do
      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['simple'],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      capture_io do
        suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      # Temporary files should be cleaned up
      temp_files = Dir.glob(File.join(@out_path, 'temp*.json'))
      assert_empty temp_files
    end

    it 'uses RESULT_JSON_PATH env var when set and preserves the file' do
      custom_json_path = File.join(@out_path, 'custom_result.json')
      ENV['RESULT_JSON_PATH'] = custom_json_path

      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['simple'],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      capture_io do
        suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert File.exist?(custom_json_path), "Expected #{custom_json_path} to exist but it was deleted"
      result = JSON.parse(File.read(custom_json_path))
      assert_includes result, 'bench'
    ensure
      ENV.delete('RESULT_JSON_PATH')
      FileUtils.rm_f(custom_json_path)
    end

    it 'filters benchmarks by name_filters' do
      # Create multiple benchmarks
      File.write('benchmarks/bench_a.rb', <<~RUBY)
        require 'json'
        result = { 'warmup' => [0.001], 'bench' => [0.001], 'rss' => 10485760 }
        File.write(ENV['RESULT_JSON_PATH'], JSON.generate(result))
      RUBY

      File.write('benchmarks/bench_b.rb', <<~RUBY)
        require 'json'
        result = { 'warmup' => [0.001], 'bench' => [0.001], 'rss' => 10485760 }
        File.write(ENV['RESULT_JSON_PATH'], JSON.generate(result))
      RUBY

      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['bench_a'],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      bench_data = nil
      capture_io do
        bench_data, _ = suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert_includes bench_data, 'bench_a'
      refute_includes bench_data, 'bench_b'
    end
  end

  describe '#benchmarks' do
    it 'returns discovered benchmark entries' do
      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['simple'],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      entries = suite.benchmarks
      assert_instance_of Array, entries
      assert_equal 1, entries.length
      assert_equal 'simple', entries.first.name
    end

    it 'memoizes the result' do
      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['simple'],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      assert_same suite.benchmarks, suite.benchmarks
    end
  end

  describe 'Callgrind command wrapping' do
    def capture_benchmark_command(harness, script: 'benchmarks/simple.rb', status: 0)
      suite = BenchmarkSuite.new(categories: [], name_filters: [], out_path: @out_path,
                                 harness: harness, harness_explicit: true, no_pinning: true)
      command = nil
      child_env = nil
      check_call = lambda do |cmd, **options|
        command = cmd
        child_env = options[:env]
        File.write(ENV.fetch('RESULT_JSON_PATH'), JSON.generate('warmup' => [], 'bench' => [1.0])) if status == 0
        { success: status == 0, status: Struct.new(:exitstatus).new(status) }
      end
      result = nil
      BenchmarkRunner.stub(:check_call, check_call) do
        result = suite.send(:run_single_benchmark, script, File.join(@out_path, 'result.json'),
                            ['/path with spaces/ruby', '--yjit'], ['taskset', '-c', '2'], {}, harness)
      end
      [command, child_env, result]
    end

    it 'wraps Ruby after CPU pinning and preserves Ruby flags and the harness' do
      command, env, result = capture_benchmark_command('callgrind')
      assert_equal ['taskset', '-c', '2', 'valgrind', '--tool=callgrind', '--instr-atstart=no'], command.take(6)
      assert_equal "--callgrind-out-file=#{@out_path}/callgrind-simple.out.%p", command[6]
      assert_equal ['/path with spaces/ruby', '--yjit', '-r', File.join(BenchmarkSuite::HARNESS_DIR, 'callgrind'),
                    File.expand_path('benchmarks/simple.rb')], command.drop(7)
      assert_equal 'callgrind', env['HARNESS']
      assert_equal command, Shellwords.split(result[:command])
      assert_nil ENV['RESULT_JSON_PATH']
    end

    it 'uses the benchmark directory name for macrobenchmarks' do
      command, = capture_benchmark_command('callgrind', script: 'benchmarks/railsbench/benchmark.rb')
      assert_equal "--callgrind-out-file=#{@out_path}/callgrind-railsbench.out.%p", command[6]
    end

    it 'does not wrap other harnesses' do
      command, env, = capture_benchmark_command('once')
      assert_equal ['taskset', '-c', '2', '/path with spaces/ruby', '--yjit'], command.take(5)
      refute_includes command, 'valgrind'
      assert_equal 'once', env['HARNESS']
    end

    it 'propagates Valgrind failure and restores the result path' do
      ENV['RESULT_JSON_PATH'] = 'original.json'
      _, _, result = capture_benchmark_command('callgrind', status: 7)
      refute result[:success]
      assert_equal 7, result[:status].exitstatus
      assert_equal 'original.json', ENV['RESULT_JSON_PATH']
    end
  end

  describe '#run_benchmark' do
    it 'returns data hash on success' do
      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['simple'],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      entry = suite.benchmarks.first
      result = nil
      capture_io do
        result = suite.run_benchmark(entry, ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert_equal 'simple', result[:name]
      assert_instance_of Hash, result[:data]
      assert_includes result[:data], 'warmup'
      assert_includes result[:data], 'bench'
      assert_includes result[:data], 'rss'
      assert_equal 'default', result[:harness]
      assert_nil result[:failure]
    end

    it 'returns failure hash on error' do
      File.write('benchmarks/failing.rb', "exit(1)\n")

      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['failing'],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      entry = suite.benchmarks.first
      result = nil
      capture_io do
        result = suite.run_benchmark(entry, ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert_equal 'failing', result[:name]
      assert_nil result[:data]
      assert_equal 1, result[:failure]
      assert_equal 'default', result[:harness]
    end

    it 'produces same data as run for the same benchmark' do
      suite = BenchmarkSuite.new(
        categories: [],
        name_filters: ['simple'],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      entry = suite.benchmarks.first
      single_result = nil
      capture_io do
        single_result = suite.run_benchmark(entry, ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      run_data = nil
      capture_io do
        run_data, _ = suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      assert_equal run_data['simple'].keys.sort, single_result[:data].keys.sort
    end

    it 'loads the selected harness when HARNESS is set in the environment' do
      loader_path = File.expand_path('../lib/harness/loader', __dir__)
      harness_dir = File.expand_path('../harness', __dir__)
      File.write('benchmarks/harness_probe.rb', <<~RUBY)
        require #{loader_path.inspect}
        require 'json'
        harnesses = $LOADED_FEATURES.filter_map { |f| File.basename(f, '.rb') if File.dirname(f) == #{harness_dir.inspect} }
        File.write(ENV['RESULT_JSON_PATH'], JSON.generate('warmup' => [], 'bench' => [0.001], 'harnesses' => harnesses))
      RUBY
      suite = BenchmarkSuite.new(categories: [], name_filters: ['harness_probe'], out_path: @out_path, harness: 'default', harness_explicit: true, no_pinning: true)

      result = nil
      ENV['HARNESS'] = 'once'
      begin
        capture_io do
          result = suite.run_benchmark(suite.benchmarks.first, ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
        end
      ensure
        ENV.delete('HARNESS')
      end

      assert_equal ['default'], result[:data]['harnesses']
    end

    describe 'on Windows' do
      before do
        File.write('benchmarks/pin_cpu.rb', <<~RUBY)
          require 'json'
          File.write(ENV['RESULT_JSON_PATH'], JSON.generate('pid' => Process.pid, 'warmup' => [], 'bench' => [0.001]))
        RUBY
      end

      # Returns the CPUs Windows::Pinning was asked to pin the benchmark to, without pinning anything.
      def cpus_pinned_by_runner(ruby_description: 'ruby 3.2.0', **options)
        suite = BenchmarkSuite.new(categories: [], name_filters: ['pin_cpu'], out_path: @out_path, harness: 'default', **options)
        cpus = []
        result = nil
        pinned_system = ->(cpu, env, *command, **opts) { cpus << cpu if cpu; Kernel.system(env, *command, **opts) }
        Windows::Pinning.stub(:system, pinned_system) do
          suite.stub(:windows?, true) do
            suite.stub(:linux?, false) do
              capture_io do
                result = suite.run_benchmark(suite.benchmarks.first, ruby: [RbConfig.ruby], ruby_description: ruby_description)
              end
            end
          end
        end
        assert result[:data], 'the benchmark should succeed'
        cpus
      end

      it 'pins the benchmark from the runner' do
        assert_equal [[(Etc.nprocessors / 3) - 1, 0].max], cpus_pinned_by_runner
      end

      it 'does not pin with no_pinning' do
        assert_empty cpus_pinned_by_runner(no_pinning: true)
      end

      it 'does not pin other Ruby implementations' do
        assert_empty cpus_pinned_by_runner(ruby_description: 'truffleruby 24.0.0')
      end

      # Runs the benchmark with the runner reading fixed peaks from the process that spawn starts, and
      # returns its data and stderr.
      def run_with_peaks(spawn = ->(env, *command, **opts) { Process.spawn(env, *command, **opts) })
        suite = BenchmarkSuite.new(categories: [], name_filters: ['pin_cpu'], out_path: @out_path, harness: 'default')
        pinned_system = lambda do |_cpu, env, *command, **opts, &block|
          pid = spawn.call(env, *command, **opts)
          block.call(pid)
          Process.wait(pid)
          $?.success?
        end
        result = err = nil
        Windows::Pinning.stub(:system, pinned_system) do
          Windows::Memory.stub(:open, ->(_pid) { :process }) do
            Windows::Memory.stub(:peaks, ->(process) { { 'maxrss' => 1024, 'peak_commit_charge' => 2048 } if process == :process }) do
              suite.stub(:windows?, true) do
                suite.stub(:linux?, false) do
                  _, err = capture_io do
                    result = suite.run_benchmark(suite.benchmarks.first, ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
                  end
                end
              end
            end
          end
        end
        [result[:data], err]
      end

      it 'records the peak memory that the runner reads from the benchmark process' do
        data, = run_with_peaks
        assert_equal 1024, data['maxrss']
        assert_equal 2048, data['peak_commit_charge']
      end

      it 'writes the peak memory to RESULT_JSON_PATH' do
        ENV['RESULT_JSON_PATH'] = File.join(@out_path, 'custom_result.json')
        run_with_peaks
        assert_equal 1024, JSON.parse(File.read(ENV['RESULT_JSON_PATH']))['maxrss']
      end

      it 'does not record the peak memory of a wrapper that runs the benchmark in another process' do
        wrapper = ->(env, *command, **opts) { Process.spawn(env, RbConfig.ruby, '-e', 'exit system(*ARGV)', '--', *command, **opts) }
        data, err = run_with_peaks(wrapper)
        refute_includes data, 'maxrss'
        refute_includes data, 'peak_commit_charge'
        assert_match(/Not recording the peak memory/, err)
      end
    end
  end

  describe 'integration with BenchmarkFilter' do
    it 'uses BenchmarkFilter to match benchmarks' do
      # Create benchmarks with different categories
      File.write('benchmarks/micro_bench.rb', <<~RUBY)
        require 'json'
        result = { 'warmup' => [0.001], 'bench' => [0.001], 'rss' => 10485760 }
        File.write(ENV['RESULT_JSON_PATH'], JSON.generate(result))
      RUBY

      metadata = {
        'micro_bench' => { 'category' => 'micro' },
        'simple' => { 'category' => 'other' }
      }
      File.write('benchmarks.yml', YAML.dump(metadata))

      suite = BenchmarkSuite.new(
        categories: ['micro'],
        name_filters: [],
        out_path: @out_path,
        harness: 'default',
        no_pinning: true
      )

      bench_data = nil
      capture_io do
        bench_data, _ = suite.run(ruby: [RbConfig.ruby], ruby_description: 'ruby 3.2.0')
      end

      # Should only include micro category benchmarks
      assert_includes bench_data, 'micro_bench'
      refute_includes bench_data, 'simple'
    end
  end
end
