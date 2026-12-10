# frozen_string_literal: true

require "json"

module Binpacker
  class Worker
    attr_reader :id, :status, :example_count, :passed_count

    def initialize(id, runner_class, passthrough: [], quiet: false, impact: false)
      @id = id
      @runner_class = runner_class
      @passthrough = passthrough
      @quiet = quiet
      @impact = impact
      @status = :created
      @timings = []
      @impacts = []
      @exit_code = 0
      @example_count = 0
      @passed_count = 0
      @read_buffer = +""
    end

    def start
      worker_script = File.expand_path("../../exe/binpacker-worker", __dir__)

      @stdin_r, @stdin_w = IO.pipe(encoding: "UTF-8")
      @stdout_r, @stdout_w = IO.pipe(encoding: "UTF-8")
      @output_r, @output_w = IO.pipe(encoding: "UTF-8")
      @stderr_r, @stderr_w = IO.pipe(encoding: "UTF-8")

      @pid = Process.spawn(
        RbConfig.ruby, worker_script,
        "--runner", @runner_class.runner_name,
        "--id", @id.to_s,
        *passthrough_args,
        *(@impact ? ["--impact"] : []),
        in: @stdin_r, out: @output_w, err: @stderr_w, 3 => @stdout_w,
        close_others: true
      )

      @stdin_r.close; @stdout_w.close; @output_w.close; @stderr_w.close

      @output_thread = Thread.new do
        forward = !@quiet
        loop do
          chunk = @output_r.readpartial(4096)
          begin
            $stdout.write chunk if forward
          rescue IOError, Errno::EPIPE
            forward = false
          end
        end
      rescue EOFError, IOError
      end

      @stderr_thread = Thread.new do
        @stderr_r.each_line { |line| $stderr.write line unless @quiet }
      end

      ready_line = read_line(timeout: 30)
      if ready_line && ready_line != :eof
        data = JSON.parse(ready_line.strip)
        @status = :ready if data.is_a?(Hash) && data["type"] == "ready"
      end

      raise WorkerError, "worker #{@id} failed to start" unless @status == :ready
      self
    rescue JSON::ParserError
      @status = :error
      raise WorkerError, "worker #{@id} sent invalid ready signal"
    end

    def send_tests(tests)
      tests.each { |t| write_message({ file: t.file, name: t.name }) }
    rescue Errno::EPIPE, IOError
      dispatch_failed
    end

    def send_test(test)
      write_message({ file: test.file, name: test.name })
    rescue Errno::EPIPE, IOError
      dispatch_failed
    end

    def batch_done
      write_message({ type: "done" })
    rescue Errno::EPIPE, IOError
      dispatch_failed
    end

    def signal_done
      write_message({ type: "done" })
      @stdin_w.close
    rescue Errno::EPIPE, IOError
      dispatch_failed
    end

    def wait_for_batch
      deadline = Time.now + 300
      while Time.now < deadline
        begin
          line = read_line(timeout: 1)
          return nil unless line
          if line == :eof
            reap_after_eof
            reap_crashed
            return nil
          end
          next unless line.strip.start_with?("{")
          data = JSON.parse(line.strip)

          if data["type"] == "timing"
            @timings << { file: data["file"], name: data["name"], time: data["time"] }
          elsif data["type"] == "impact"
            @impacts << impact_record(data)
          elsif data["type"] == "batch_result"
            @exit_code = data["passed"] ? 0 : 1
            @example_count += data["total"] || 0
            @passed_count += data["passed_count"] || 0
            return {
              timings: [],
              exit_code: @exit_code,
              examples: data["total"] || 0,
              passed: data["passed_count"] || 0
            }
          elsif data["type"] == "result"
            @exit_code = data["exit_code"]
            @passed = data["passed"]
            @example_count = data["total"] || 0
            @passed_count = data["passed_count"] || 0
            return {
              timings: [],
              exit_code: @exit_code,
              examples: @example_count,
              passed: @passed_count
            }
          end
        rescue JSON::ParserError
        end
      end
      nil
    end

    def collect_results(expect_result: true)
      @status = :running
      received_result = false

      loop do
        line = read_line(timeout: 1)
        next unless line
        if line == :eof
          reap_after_eof
          break
        end
        data = JSON.parse(line.strip)
        unless data.is_a?(Hash)
          $stdout.write line
          next
        end
        case data["type"]
        when "timing"
          @timings << { file: data["file"], name: data["name"], time: data["time"] }
        when "impact"
          @impacts << impact_record(data)
        when "result"
          received_result = true
          @exit_code = data["exit_code"]
          @passed = data["passed"]
          @example_count = data["total"] || 0
          @passed_count = data["passed_count"] || 0
        when "batch_result"
          received_result = true
          @exit_code = data["passed"] ? 0 : 1
          @passed = data["passed"]
          @example_count = data["total"] || 0
          @passed_count = data["passed_count"] || 0
        when "output"
          $stdout.write data["text"] if data["text"]
        end
      rescue JSON::ParserError
        $stdout.write line
      end

      process_status = @process_status || Process.wait2(@pid).last
      @status = !process_status.signaled? && (received_result || !expect_result) ? :finished : :crashed
      @exit_code = 1 unless process_status.success? && @status == :finished
      @status
    rescue Errno::ECHILD
      @status = :crashed
      @exit_code = 1
      @status
    end

    def timings
      @timings
    end

    # Per-Test reached methods the worker recorded under impact.record, as { file:, name:, reached: }.
    def impacts
      @impacts
    end

    def success?
      @status != :crashed && @exit_code == 0
    end

    def cleanup
      kill! if @pid && %i[created error running ready crashed].include?(@status) && !@process_status
      @stderr_thread&.kill
      @output_thread&.join(0.1)
      @output_thread&.kill
      [@stdin_w, @stdout_r, @output_r, @stderr_r].each { |io| io&.close unless io&.closed? }
    rescue IOError
    end

    private

    def impact_record(data)
      { file: data["file"], name: data["name"], reached: data["reached"] || {} }
    end

    def write_message(message)
      data = "#{JSON.generate(message)}\n"
      until data.empty?
        dispatch_failed if worker_exited?
        written = @stdin_w.write_nonblock(data, exception: false)
        if written == :wait_writable
          IO.select(nil, [@stdin_w], nil, 0.1)
        else
          data = data.byteslice(written..) || raise(WorkerError, "invalid control pipe write length")
        end
      end
    end

    def reap_after_eof
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.1
      until worker_exited?
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          Process.kill("KILL", @pid)
          @process_status = Process.wait2(@pid).last
          break
        end
        sleep 0.01
      end
    rescue Errno::ESRCH, Errno::ECHILD
    end

    def dispatch_failed
      @status = :crashed
      @exit_code = 1
      raise WorkerError, "worker #{@id} control pipe closed"
    end

    def worker_exited?
      return true if @process_status

      result = Process.waitpid2(@pid, Process::WNOHANG)
      @process_status = result.last if result
      !@process_status.nil?
    rescue Errno::ECHILD
      true
    end

    def reap_crashed
      @process_status = Process.wait2(@pid).last unless @process_status
    rescue Errno::ECHILD
    ensure
      @status = :crashed
      @exit_code = 1
    end

    def passthrough_args
      return [] if @passthrough.empty?

      worker_arg = @runner_class.runner_name == "minitest" ? "--minitest-arg" : "--rspec-arg"
      @passthrough.flat_map { |arg| [worker_arg, arg] }
    end

    def kill!
      return if worker_exited?

      Process.kill("KILL", @pid)
      @process_status = Process.wait2(@pid).last
    rescue Errno::ESRCH, Errno::ECHILD
    end

    def read_line(timeout: 1)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      loop do
        if worker_exited?
          @drain_deadline ||= Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
          return :eof if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= @drain_deadline
        end
        if (newline = @read_buffer.index("\n"))
          return @read_buffer.slice!(0, newline + 1)
        end
        remaining = (@drain_deadline || deadline) - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return nil if remaining <= 0
        next unless IO.select([@stdout_r], nil, nil, [remaining, 0.1].min)

        chunk = @stdout_r.read_nonblock(4096, exception: false)
        return :eof if chunk.nil?
        @read_buffer << chunk unless chunk == :wait_readable
      end
    rescue IOError, Errno::EPIPE
      nil
    end
  end
end
