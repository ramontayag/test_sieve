# frozen_string_literal: true

require "fileutils"
require "json"
require "minitest/test"
require "securerandom"

module TestSieve
  module Minitest
    # Records file-level Ruby line coverage per test file using Coverage.peek_result diffs.
    #
    # Requires Ruby Coverage in :lines mode (e.g. via test_sieve/minitest/coverage_preload).
    # +output+ is always treated as a directory path (created if missing); each process writes
    # a collision-free +coverage-<pid>-<hex>.json+ file inside it.
    #
    # Process-based parallelism (PARALLEL_WORKERS / fork) is supported. Threaded Minitest
    # (parallelize_me!) is not supported and disables attribution if detected.
    class CoverageCollector < ::Minitest::AbstractReporter
      class << self
        attr_reader :current

        def install!(output:, root: Dir.pwd, commit: nil, source_prefixes: %w[app/ lib/])
          return nil if output.nil? || output.to_s.strip.empty?

          @configuration = {
            output: output.to_s,
            root: root.to_s,
            commit: commit&.to_s,
            source_prefixes: Array(source_prefixes)
          }
          return nil unless start_coverage!

          unless @registered
            ::Minitest.register_plugin(self)
            @registered = true
          end

          unless @at_exit_registered
            at_exit { TestSieve::Minitest::CoverageCollector.current&.flush }
            @at_exit_registered = true
          end
          nil
        end

        def minitest_plugin_init(_options)
          return unless @configuration

          @current = new(**@configuration)
          ::Minitest.reporter << @current
          ::Minitest::Test.prepend(TestTracking) unless ::Minitest::Test < TestTracking
        end

        def valid_lines_peek?(peek)
          return false unless peek.is_a?(Hash)
          return true if peek.empty?

          peek.each_value.all? { |data| data.is_a?(Hash) && data[:lines].is_a?(Array) }
        end

        private

        def start_coverage!
          require "coverage"
          if ::Coverage.running?
            unless valid_lines_peek?(::Coverage.peek_result)
              warn "TestSieve::Minitest::CoverageCollector: Coverage is already running without :lines mode; disabling"
              return false
            end
          else
            ::Coverage.start(lines: true, eval: true)
          end
          true
        rescue LoadError, StandardError => error
          warn "TestSieve::Minitest::CoverageCollector: coverage unavailable (#{error.class}: #{error.message})"
          false
        end
      end

      module TestTracking
        def run
          CoverageCollector.current&.enter(self)
          super
        end
      end
      private_constant :TestTracking

      def initialize(output:, root: Dir.pwd, commit: nil, source_prefixes: %w[app/ lib/])
        super()
        @output = output.to_s
        @root = resolve_root(root)
        @root_prefix = @root.end_with?(File::SEPARATOR) ? @root : "#{@root}#{File::SEPARATOR}"
        @commit = commit
        @source_prefixes = Array(source_prefixes).map(&:to_s)
        @parent_pid = Process.pid
        @pid = Process.pid
        @mutex = Mutex.new
        @runner_thread = nil
        @normalized_paths = {}
        @tests = {}
        @current_test_file = nil
        @baseline = nil
        @entered_in_pid = nil
        @flushed_pid = nil
        @disabled = false
      end

      def start
        # Baseline is captured lazily on first test entry so pre-run setup is excluded.
      end

      def enter(test)
        return if @disabled

        ensure_current_process!
        test_file = relative_test_file(test)
        return unless test_file

        @mutex.synchronize do
          return if @disabled

          @runner_thread ||= Thread.current
          if Thread.current != @runner_thread
            disable!("concurrent test threads (e.g. parallelize_me!) are not supported")
            return
          end

          @entered_in_pid = Process.pid
          @tests[test_file] ||= {}
          return if @current_test_file == test_file

          current = snapshot
          return unless current

          record_diff(@current_test_file, @baseline, current) if @current_test_file && @baseline
          @current_test_file = test_file
          @baseline = current
        end
      rescue StandardError => error
        disable!(error)
      end

      def report
        flush
      end

      def flush
        ensure_current_process!
        @mutex.synchronize do
          return if @flushed_pid == Process.pid
          return if Process.pid != @parent_pid && @entered_in_pid != Process.pid

          @flushed_pid = Process.pid
          if !@disabled && @current_test_file && @baseline
            current = snapshot
            record_diff(@current_test_file, @baseline, current) if current
          end
          @current_test_file = nil
          @baseline = nil
          write_output unless @disabled
        end
      rescue StandardError => error
        warn "TestSieve::Minitest::CoverageCollector: could not write coverage (#{error.class}: #{error.message})"
      end

      private

      def resolve_root(root)
        File.realpath(root.to_s)
      rescue SystemCallError
        File.expand_path(root.to_s)
      end

      def ensure_current_process!
        return if @pid == Process.pid

        @pid = Process.pid
        @mutex = Mutex.new
        @runner_thread = nil
        @current_test_file = nil
        @baseline = nil
        @tests = {}
        @entered_in_pid = nil
        @flushed_pid = nil
      end

      def snapshot
        unless defined?(::Coverage) && ::Coverage.running?
          disable!("Coverage is not running")
          return nil
        end

        raw = ::Coverage.peek_result
        unless self.class.valid_lines_peek?(raw)
          disable!("Coverage is running without :lines mode")
          return nil
        end

        result = {}
        raw.each do |path, data|
          rel = normalize_source_path(path)
          next unless rel

          result[rel] = data[:lines].dup
        end
        result
      end

      def record_diff(test_file, before, after)
        covered = (@tests[test_file] ||= {})
        after.each do |rel, after_lines|
          covered[rel] = true if line_counts_increased?(before[rel], after_lines)
        end
      end

      def line_counts_increased?(before_lines, after_lines)
        after_lines.each_with_index do |count, idx|
          next if count.nil?

          prev = before_lines ? before_lines[idx] : 0
          prev = 0 if prev.nil?
          return true if count > prev
        end
        false
      end

      def normalize_source_path(path)
        return @normalized_paths[path] if @normalized_paths.key?(path)

        rel = relative_to_root(path)
        @normalized_paths[path] = (rel && matches_source_prefix?(rel) ? rel : nil)
      end

      def relative_to_root(path)
        return nil unless path.is_a?(String) && !path.empty?
        return nil if path.start_with?("(", "<")

        expanded = File.expand_path(path, @root)
        return expanded.delete_prefix(@root_prefix) if expanded.start_with?(@root_prefix)

        if File.exist?(expanded)
          real = File.realpath(expanded)
          return real.delete_prefix(@root_prefix) if real.start_with?(@root_prefix)
        end
        nil
      rescue SystemCallError
        nil
      end

      def matches_source_prefix?(rel)
        @source_prefixes.any? do |prefix|
          if prefix.end_with?("/")
            rel.start_with?(prefix)
          else
            rel == prefix || rel.start_with?("#{prefix}/")
          end
        end
      end

      def relative_test_file(test)
        location = test.method(test.name).source_location
        relative_to_root(location&.first)
      rescue NameError
        nil
      end

      def destination_path
        File.join(@output, "coverage-#{Process.pid}-#{SecureRandom.hex(4)}.json")
      end

      def write_output
        FileUtils.mkdir_p(@output)
        dest = destination_path
        sorted_tests = @tests.keys.sort.each_with_object({}) do |test_file, out|
          out[test_file] = @tests[test_file].keys.sort
        end
        payload = {
          "version" => 1,
          "commit" => @commit,
          "pid" => Process.pid,
          "ruby" => RUBY_VERSION,
          "tests" => sorted_tests
        }
        temp = "#{dest}.tmp.#{Process.pid}.#{Thread.current.object_id}"
        File.write(temp, JSON.generate(payload))
        File.rename(temp, dest)
      end

      def disable!(reason)
        return if @disabled

        @disabled = true
        message = reason.is_a?(Exception) ? "#{reason.class}: #{reason.message}" : reason.to_s
        warn "TestSieve::Minitest::CoverageCollector: disabled (#{message})"
      end
    end
  end
end
