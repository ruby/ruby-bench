require_relative 'test_helper'
require 'json'
require 'open3'
require 'rbconfig'
require 'tmpdir'

describe 'Harness RSS measurement' do
  def repo_root
    File.expand_path('..', __dir__)
  end

  def run_harness_script(script, env: {})
    Dir.mktmpdir do |dir|
      result_path = File.join(dir, 'results.json')
      clean_env = {
        'RUBYOPT' => nil,
        'RUBYLIB' => nil,
        'BUNDLE_GEMFILE' => nil,
        'BUNDLER_SETUP' => nil,
        'WARMUP_ITRS' => '1',
        'MIN_BENCH_ITRS' => '1',
        'MIN_BENCH_TIME' => '0',
        'RESULT_JSON_PATH' => result_path,
      }.merge(env)
      stdout, stderr, status = Open3.capture3(clean_env, RbConfig.ruby, '-w', '-e', script, chdir: repo_root)
      data = File.exist?(result_path) ? JSON.parse(File.read(result_path)) : nil
      [stdout, stderr, status, data]
    end
  end

  it 'does not load fiddle in the default harness' do
    script = <<~RUBY
      require #{File.join(repo_root, 'harness/default').inspect}
      run_benchmark(1) { 1 + 1 }
      puts "fiddle_defined=\#{defined?(Fiddle) ? true : false}"
      puts "fiddle_spec=\#{Gem.loaded_specs.key?('fiddle')}"
    RUBY

    stdout, stderr, status, data = run_harness_script(script)

    assert status.success?, "#{stdout}\n#{stderr}"
    assert_equal '', stderr
    assert_includes stdout, 'fiddle_defined=false'
    assert_includes stdout, 'fiddle_spec=false'

    if RbConfig::CONFIG['host_os'].match?(/linux/)
      assert_kind_of Integer, data['rss']
      assert_operator data['rss'], :>, 0
      assert_kind_of Integer, data['maxrss']
      assert_operator data['maxrss'], :>=, data['rss']
      assert_equal 1, data['rss_samples'].size
      assert_match(/^RSS: \d+\.\dMiB$/, stdout)
      assert_match(/^MAXRSS: \d+\.\dMiB$/, stdout)
    elsif RbConfig::CONFIG['host_os'].match?(/mswin|mingw|windows/i)
      refute data.key?('rss')
      refute data.key?('maxrss')
      refute data.key?('rss_samples')
      refute_match(/^RSS:/, stdout)
      refute_match(/^MAXRSS:/, stdout)
    end
  end

  it 'reads VmRSS and VmHWM from /proc/self/status on Linux when smaps_rollup is absent' do
    script = <<~RUBY
      require 'json'
      require #{File.join(repo_root, 'lib/harness').inspect}
      RbConfig::CONFIG['host_os'] = 'linux'
      File.singleton_class.prepend(Module.new do
        def exist?(path)
          return false if path == '/proc/self/smaps_rollup'
          return true if path == '/proc/self/status'
          super
        end
        def read(path, *args, **kwargs)
          if path == '/proc/self/status'
            "Name:\truby\\nVmHWM:\t   20480 kB\\nVmRSS:\t   10240 kB\\n"
          else
            super
          end
        end
      end)
      puts JSON.generate('rss' => get_rss, 'maxrss' => get_maxrss)
    RUBY

    stdout, stderr, status, _data = run_harness_script(script)

    assert status.success?, "#{stdout}\n#{stderr}"
    assert_equal '', stderr
    result = JSON.parse(stdout.lines.last)
    assert_equal 10240 * 1024, result['rss']
    assert_equal 20480 * 1024, result['maxrss']
  end

  it 'omits RSS fields and avoids spawning ps on Windows' do
    script = <<~RUBY
      require #{File.join(repo_root, 'harness/default').inspect}
      RbConfig::CONFIG['host_os'] = 'mingw32'
      IO.singleton_class.prepend(Module.new do
        def popen(*)
          raise 'ps must not be spawned on Windows'
        end
      end)
      run_benchmark(1) { 1 + 1 }
    RUBY

    stdout, stderr, status, data = run_harness_script(script)

    assert status.success?, "#{stdout}\n#{stderr}"
    assert_equal '', stderr
    refute data.key?('rss')
    refute data.key?('maxrss')
    refute data.key?('rss_samples')
    refute_match(/^RSS:/, stdout)
    refute_match(/^MAXRSS:/, stdout)
  end

  it 'uses ps with /bin/ps fallback on macOS and returns nil for maxrss' do
    script = <<~RUBY
      require 'json'
      require #{File.join(repo_root, 'lib/harness').inspect}
      RbConfig::CONFIG['host_os'] = 'darwin25'
      tried = []
      IO.singleton_class.prepend(Module.new do
        define_method(:popen) do |cmd, *args, **kwargs, &blk|
          tried << cmd.first
          if cmd.first == '/bin/ps'
            raise Errno::ENOENT
          elsif cmd.first == 'ps'
            super([RbConfig.ruby, '-e', 'puts "  4096"'], *args, **kwargs, &blk)
          else
            super(cmd, *args, **kwargs, &blk)
          end
        end
      end)
      puts JSON.generate('rss' => get_rss, 'maxrss' => get_maxrss, 'tried' => tried)
    RUBY

    stdout, stderr, status, _data = run_harness_script(script)

    assert status.success?, "#{stdout}\n#{stderr}"
    assert_equal '', stderr
    result = JSON.parse(stdout.lines.last)
    assert_equal ['/bin/ps', 'ps'], result['tried']
    assert_equal 4096 * 1024, result['rss']
    assert_nil result['maxrss']
  end

  it 'skips scenario RSS output and omits memory fields when RSS is unavailable' do
    skip 'target Ruby has no Ractor' unless defined?(Ractor)
    script = <<~RUBY
      require #{File.join(repo_root, 'harness/ractor').inspect}
      RbConfig::CONFIG['host_os'] = 'mingw32'
      run_benchmark(1, scenario: true) { |_count| nil }
    RUBY

    stdout, stderr, status, data = run_harness_script(
      script,
      env: { 'RUBY_BENCH_RACTORS' => '1', 'RACTOR_MEM_SETTLE_SLEEP' => '0' }
    )

    assert status.success?, "#{stdout}\n#{stderr}"
    assert_equal 'scenario', data['ractor_mode']
    assert_equal 1, data.dig('bench_by_ractors', '1').size
    refute data.key?('ractor_mem_base_rss')
    refute data.key?('ractor_mem_medians')
    refute data.key?('ractor_mem_samples')
    refute data.key?('rss')
    refute data.key?('maxrss')
    refute_includes stdout, 'base RSS:'
    refute_includes stdout, 'retained'
    refute_includes stdout, 'peak'
    refute_includes stdout, 'BENCH_METRIC'
    refute_includes stdout, '0.0MiB'
    assert_match(/^r:\s+itr:\s+time$/, stdout)
    assert_match(/^1\s+#1:\s+\d+ms$/, stdout)
  end
end
