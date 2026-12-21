require_relative 'test_helper'
require_relative '../lib/windows_memory'
require 'rbconfig'

describe WindowsMemory do
  before do
    skip 'kernel32 exists only on Windows' unless RbConfig::CONFIG['host_os'].match?(/mswin|mingw/)
    begin
      require 'fiddle'
    rescue LoadError
      skip 'Bundler hides fiddle unless the Gemfile lists it'
    end
  end

  it 'reads the peaks of a process after it exits' do
    size = 64 * 1024 * 1024
    pid = Process.spawn(RbConfig.ruby, '-e', "'x' * #{size}")
    process = WindowsMemory.open(pid)
    Process.wait(pid)
    peaks = WindowsMemory.peaks(process)
    assert_operator peaks['maxrss'], :>=, size
    assert_operator peaks['peak_commit_charge'], :>=, size
  end

  it 'returns nil with a warning if the process cannot be opened' do
    _, err = capture_io { assert_nil WindowsMemory.open(0) }
    assert_match(/Failed to open the benchmark process/, err)
  end
end
