# frozen_string_literal: true

require_relative 'kernel32'

module Windows
  # The harness cannot read memory counters on Windows without fiddle, so the runner reads the peaks of a
  # benchmark process from outside. A handle opened before the process exits keeps its counters readable.
  module Memory
    PROCESS_QUERY_LIMITED_INFORMATION = 0x1000

    class << self
      # Returns a handle to the process for peaks, or nil.
      def open(pid)
        Kernel32.load_fiddle
        process = Kernel32.function('OpenProcess', [Fiddle::TYPE_INT, Fiddle::TYPE_INT, Fiddle::TYPE_INT], Fiddle::TYPE_VOIDP)
          .call(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid)
        raise "OpenProcess failed" if process.null?
        process
      rescue LoadError, StandardError => e
        warn "Failed to open the benchmark process: #{e.message}"
        nil
      end

      # Returns the peak working set as maxrss and the peak commit charge (PeakPagefileUsage, the private
      # memory the process committed) in bytes, then closes the handle.
      def peaks(process)
        # PROCESS_MEMORY_COUNTERS: two DWORDs followed by eight SIZE_Ts.
        buffer = "\0".b * (8 + 8 * Fiddle::SIZEOF_SIZE_T)
        buffer[0, 4] = [buffer.bytesize].pack('L')
        get_info = Kernel32.function('K32GetProcessMemoryInfo', [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT], Fiddle::TYPE_INT)
        raise "K32GetProcessMemoryInfo failed" if get_info.call(process, buffer, buffer.bytesize).zero?

        peak_working_set, *, peak_commit_charge = buffer.unpack('x8J8')
        { "maxrss" => peak_working_set, "peak_commit_charge" => peak_commit_charge }
      rescue StandardError => e
        warn "Failed to read the memory of the benchmark: #{e.message}"
        nil
      ensure
        Kernel32.function('CloseHandle', [Fiddle::TYPE_VOIDP], Fiddle::TYPE_INT).call(process)
      end
    end
  end
end
