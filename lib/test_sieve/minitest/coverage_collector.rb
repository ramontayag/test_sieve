# frozen_string_literal: true

require "fileutils"
require "json"
require "minitest/test"

module TestSieve
  module Minitest
    # Records file-level Ruby line coverage per test file using Coverage.peek_result diffs.
    #
    # Parallel worker path convention:
    # - When +output+ is an existing directory or ends with a path separator, each process writes
    #   +<output>/coverage-<pid>.json+.
    # - When +output+ is a file path, the initial process writes +<output>+ and forked worker
    #   processes write +<output>.<pid>.json+ so parallel workers never clobber each other.
    class CoverageCollector < ::Minitest::AbstractReporter
      class << self
        attr_reader :current

        def install!(output:, root: Dir.pwd, commit: nil, source_prefixes: %w[app/ lib/])
          return nil if output.nil? || output.to_s.empty?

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

        private

        def start_coverage!
          require "coverage"
          ::Coverage.start(lines: true, eval: true) unless ::Coverage.running?
          true
        rescue LoadError, StandardError => error
          warn "TestSieve::Minitest::CoverageCollector: coverage unavailable (#{error.class}: #{error.message})"
          false
        end
      end

      module TestTracking
        def run
          collector = CoverageCollector.current
          collector&.enter(self)
          super
        ensure
          collector&.leave
        end
      end
      private_constant :TestTracking

      def initialize(output:, root: Dir.pwd, commit: nil, source_prefixes: %w[app/ lib/])
        super()
        @output = output.to_s
        @directory_output = File.directory?(@output) || @output.end_with?(File::SEPARATOR, "/")
        @root = resolve_root(root)
        @root_prefix = @root.end_with?(File::SEPARATOR) ? @root : "#{@root}#{File::SEPARATOR}"
        @commit = commit
        @source_prefixes = Array(source_prefixes).map(&:to_s)
        @parent_pid = Process.pid
        @pid = Process.pid
        @mutex = Mutex.new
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

      def leave
        # Test-file granularity diffs at test-file transitions and on flush.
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

        result = {}
        ::Coverage.peek_result.each do |path, data|
          rel = normalize_source_path(path)
          next unless rel

          lines = data.is_a?(Hash) ? data[:lines] : data
          next unless lines.is_a?(Array)

          result[rel] = lines.dup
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
        cached = @normalized_paths[path]
        return cached || nil unless cached.nil?

        rel = relative_to_root(path)
        matched = rel && matches_source_prefix?(rel) ? rel : false
        @normalized_paths[path] = matched
        matched || nil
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
        if @directory_output
          File.join(@output, "coverage-#{Process.pid}.json")
        elsif Process.pid == @parent_pid
          @output
        else
          "#{@output}.#{Process.pid}.json"
        end
      end

      def write_output
        dest = destination_path
        FileUtils.mkdir_p(File.dirname(dest))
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
