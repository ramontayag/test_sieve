# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

class CoverageCollectorTest < Minitest::Test
  LIB_DIR = File.expand_path("../lib", __dir__)
  MINITEST_VERSION = Gem.loaded_specs.fetch("minitest").version.to_s
  FILENAME_PATTERN = /\Acoverage-\d+-[0-9a-f]{8}\.json\z/

  def setup
    @root = Dir.mktmpdir("coverage-collector")
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_noop_when_output_is_nil_or_empty
    [nil, "", "   "].each do |output|
      log, status = run_script(<<~RUBY)
        gem "minitest", #{MINITEST_VERSION.inspect}
        require "minitest/autorun"
        require "coverage"
        require "test_sieve/minitest/coverage_collector"

        TestSieve::Minitest::CoverageCollector.install!(output: #{output.inspect}, root: Dir.pwd, commit: #{("a" * 40).inspect})

        class NoopTest < Minitest::Test
          def test_coverage_not_started
            refute Coverage.running?
          end
        end
      RUBY
      assert status.success?, log
    end
  end

  def test_records_file_level_coverage_diffs_and_filters_by_source_prefixes
    write("app/models/alpha.rb", <<~RUBY)
      module Alpha
        def self.call
          1 + 1
        end
      end
    RUBY
    write("app/models/beta.rb", <<~RUBY)
      module Beta
        def self.call
          2 + 2
        end
      end
    RUBY
    write("lib/helper.rb", <<~RUBY)
      module Helper
        def self.help
          3 + 3
        end
      end
    RUBY
    write("vendor/ignored.rb", <<~RUBY)
      module Ignored
        def self.ping
          4 + 4
        end
      end
    RUBY

    write("test/alpha_test.rb", <<~RUBY)
      class AlphaTest < Minitest::Test
        def test_first
          assert_equal 2, Alpha.call
          assert_equal 8, Ignored.ping
        end

        def test_second
          assert_equal 2, Alpha.call
        end
      end
    RUBY
    write("test/beta_test.rb", <<~RUBY)
      class BetaTest < Minitest::Test
        def test_beta_and_helper
          assert_equal 4, Beta.call
          assert_equal 6, Helper.help
        end
      end
    RUBY
    write("test/empty_test.rb", <<~RUBY)
      class EmptyTest < Minitest::Test
        def test_nothing
          assert true
        end
      end
    RUBY

    output_dir = File.join(@root, "coverage")
    log, status = run_script(<<~RUBY)
      gem "minitest", #{MINITEST_VERSION.inspect}
      require "minitest/autorun"
      require "test_sieve/minitest/coverage_collector"

      TestSieve::Minitest::CoverageCollector.install!(
        output: #{output_dir.inspect},
        root: Dir.pwd,
        commit: #{("b" * 40).inspect}
      )

      require_relative "app/models/alpha"
      require_relative "app/models/beta"
      require_relative "lib/helper"
      require_relative "vendor/ignored"

      require_relative "test/alpha_test"
      require_relative "test/beta_test"
      require_relative "test/empty_test"
    RUBY
    assert status.success?, log

    files = coverage_files(output_dir)
    assert_equal 1, files.size, files.inspect
    assert_match FILENAME_PATTERN, File.basename(files.first)

    payload = JSON.parse(File.read(files.first))
    assert_equal 1, payload["version"]
    assert_equal "b" * 40, payload["commit"]
    assert_kind_of Integer, payload["pid"]
    assert_equal RUBY_VERSION, payload["ruby"]
    assert_equal(
      {
        "test/alpha_test.rb" => ["app/models/alpha.rb"],
        "test/beta_test.rb" => ["app/models/beta.rb", "lib/helper.rb"],
        "test/empty_test.rb" => []
      },
      payload["tests"]
    )
  end

  def test_creates_nonexistent_output_directory_without_trailing_slash_and_avoids_clobbering
    write("app/alpha.rb", "module Alpha; def self.call; 1; end; end\n")
    write("test/alpha_test.rb", "class AlphaTest < Minitest::Test; def test_a; assert_equal 1, Alpha.call; end; end\n")

    output_dir = File.join(@root, "nested/cov-dir")
    2.times do
      log, status = run_script(<<~RUBY)
        gem "minitest", #{MINITEST_VERSION.inspect}
        require "minitest/autorun"
        require "test_sieve/minitest/coverage_collector"

        TestSieve::Minitest::CoverageCollector.install!(
          output: #{output_dir.inspect},
          root: Dir.pwd,
          commit: #{("a" * 40).inspect}
        )

        require_relative "app/alpha"
        require_relative "test/alpha_test"
      RUBY
      assert status.success?, log
    end

    files = coverage_files(output_dir)
    assert_equal 2, files.size, files.inspect
    files.each do |file|
      assert_match FILENAME_PATTERN, File.basename(file)
      payload = JSON.parse(File.read(file))
      assert_equal ["app/alpha.rb"], payload.dig("tests", "test/alpha_test.rb")
    end
  end

  def test_preload_tracks_files_loaded_before_minitest_and_eval_templates
    write("app/models/preloaded.rb", <<~RUBY)
      module Preloaded
        VALUE = 10

        def self.compute
          VALUE + 5
        end
      end
    RUBY
    write("app/views/item.html.erb", "<%= 1 + 1 %>\n")

    write("test/preloaded_test.rb", <<~RUBY)
      class PreloadedTest < Minitest::Test
        def test_preloaded_method
          assert_equal 15, Preloaded.compute
        end
      end
    RUBY
    write("test/view_test.rb", <<~RUBY)
      class ViewTest < Minitest::Test
        def test_eval_template
          assert_equal "rendered", TemplateRenderer.render_item
        end
      end
    RUBY
    write("test/plain_test.rb", <<~RUBY)
      class PlainTest < Minitest::Test
        def test_plain
          assert true
        end
      end
    RUBY

    output_dir = File.join(@root, "coverage")
    template_path = File.join(@root, "app/views/item.html.erb")
    log, status = run_script(
      <<~RUBY,
        require_relative "app/models/preloaded"

        module TemplateRenderer
        end
        TemplateRenderer.module_eval(<<~CODE, #{template_path.inspect}, 1)
          def self.render_item
            "rendered"
          end
        CODE

        gem "minitest", #{MINITEST_VERSION.inspect}
        require "minitest/autorun"
        require "test_sieve/minitest/coverage_collector"

        TestSieve::Minitest::CoverageCollector.install!(
          output: #{output_dir.inspect},
          root: Dir.pwd,
          commit: #{("c" * 40).inspect}
        )

        require_relative "test/preloaded_test"
        require_relative "test/view_test"
        require_relative "test/plain_test"
      RUBY
      env: { "RUBYOPT" => "-I#{LIB_DIR} -rtest_sieve/minitest/coverage_preload" }
    )
    assert status.success?, log

    files = coverage_files(output_dir)
    assert_equal 1, files.size, files.inspect
    payload = JSON.parse(File.read(files.first))
    assert_equal ["app/models/preloaded.rb"], payload.dig("tests", "test/preloaded_test.rb")
    assert_equal ["app/views/item.html.erb"], payload.dig("tests", "test/view_test.rb")
    assert_equal [], payload.dig("tests", "test/plain_test.rb")
  end

  def test_custom_source_prefixes
    write("src/feature.rb", <<~RUBY)
      module Feature
        def self.run
          :ok
        end
      end
    RUBY
    write("app/other.rb", <<~RUBY)
      module Other
        def self.run
          :ignored
        end
      end
    RUBY
    write("test/feature_test.rb", <<~RUBY)
      class FeatureTest < Minitest::Test
        def test_feature
          assert_equal :ok, Feature.run
          assert_equal :ignored, Other.run
        end
      end
    RUBY

    output_dir = File.join(@root, "coverage")
    log, status = run_script(<<~RUBY)
      gem "minitest", #{MINITEST_VERSION.inspect}
      require "minitest/autorun"
      require "test_sieve/minitest/coverage_collector"

      TestSieve::Minitest::CoverageCollector.install!(
        output: #{output_dir.inspect},
        root: Dir.pwd,
        commit: #{("d" * 40).inspect},
        source_prefixes: %w[src/]
      )

      require_relative "src/feature"
      require_relative "app/other"
      require_relative "test/feature_test"
    RUBY
    assert status.success?, log

    files = coverage_files(output_dir)
    assert_equal 1, files.size, files.inspect
    payload = JSON.parse(File.read(files.first))
    assert_equal ["src/feature.rb"], payload.dig("tests", "test/feature_test.rb")
  end

  def test_parallel_workers_write_unique_files_in_directory_without_clobbering
    skip unless Process.respond_to?(:fork)

    write("app/one.rb", "module One; def self.val; 1; end; end\n")
    write("app/two.rb", "module Two; def self.val; 2; end; end\n")
    write("test/one_test.rb", "class OneTest < Minitest::Test; def test_one; assert_equal 1, One.val; end; end\n")
    write("test/two_test.rb", "class TwoTest < Minitest::Test; def test_two; assert_equal 2, Two.val; end; end\n")

    output_dir = File.join(@root, "cov-dir")

    log, status = run_script(<<~RUBY)
      gem "minitest", #{MINITEST_VERSION.inspect}
      require "minitest"
      require "test_sieve/minitest/coverage_collector"

      TestSieve::Minitest::CoverageCollector.install!(
        output: #{output_dir.inspect},
        root: Dir.pwd,
        commit: #{("e" * 40).inspect}
      )

      require_relative "app/one"
      require_relative "app/two"
      require_relative "test/one_test"
      require_relative "test/two_test"

      Minitest.reporter = Minitest::CompositeReporter.new
      TestSieve::Minitest::CoverageCollector.minitest_plugin_init({})
      Minitest.reporter.start

      pid1 = fork { OneTest.new("test_one").run }
      pid2 = fork { TwoTest.new("test_two").run }
      Process.wait(pid1)
      Process.wait(pid2)

      Minitest.reporter.report
    RUBY
    assert status.success?, log

    files = coverage_files(output_dir)
    assert_equal 3, files.size, files.inspect

    merged_tests = {}
    pids = []
    files.each do |file|
      assert_match FILENAME_PATTERN, File.basename(file)
      data = JSON.parse(File.read(file))
      assert File.basename(file).start_with?("coverage-#{data.fetch('pid')}-")
      pids << data.fetch("pid")
      merged_tests.merge!(data.fetch("tests"))
    end
    assert_equal 3, pids.uniq.size
    assert_equal ["app/one.rb"], merged_tests.fetch("test/one_test.rb")
    assert_equal ["app/two.rb"], merged_tests.fetch("test/two_test.rb")
  end

  def test_forked_child_with_no_tests_run_does_not_write_empty_file
    skip unless Process.respond_to?(:fork)

    write("app/one.rb", "module One; def self.val; 1; end; end\n")
    write("test/one_test.rb", <<~RUBY)
      class OneTest < Minitest::Test
        def test_one_with_fork
          pid = fork { exit 0 }
          Process.wait(pid)
          assert_equal 1, One.val
        end
      end
    RUBY

    output_dir = File.join(@root, "cov-fork-empty")
    log, status = run_script(<<~RUBY)
      gem "minitest", #{MINITEST_VERSION.inspect}
      require "minitest/autorun"
      require "test_sieve/minitest/coverage_collector"

      TestSieve::Minitest::CoverageCollector.install!(
        output: #{output_dir.inspect},
        root: Dir.pwd,
        commit: #{("f" * 40).inspect}
      )

      require_relative "app/one"
      require_relative "test/one_test"
    RUBY
    assert status.success?, log

    files = coverage_files(output_dir)
    assert_equal 1, files.size, files.inspect
    data = JSON.parse(File.read(files.first))
    assert_equal ["app/one.rb"], data.dig("tests", "test/one_test.rb")
  end

  def test_degrades_safely_on_io_error_without_failing_tests
    write("blocker", "not a directory")
    log, status = run_script(<<~RUBY)
      gem "minitest", #{MINITEST_VERSION.inspect}
      require "minitest/autorun"
      require "test_sieve/minitest/coverage_collector"

      TestSieve::Minitest::CoverageCollector.install!(
        output: File.join(Dir.pwd, "blocker/coverage"),
        root: Dir.pwd,
        commit: #{("a" * 40).inspect}
      )

      class SafeIoTest < Minitest::Test
        def test_passes
          assert true
        end
      end
    RUBY
    assert status.success?, log
    assert_includes log, "TestSieve::Minitest::CoverageCollector"
  end

  def test_interleaved_test_files_accumulate_all_covered_sources
    write("app/one.rb", "module One; def self.a; 1; end; def self.b; 2; end; end\n")
    write("app/two.rb", "module Two; def self.x; 3; end; end\n")
    write("app/three.rb", "module Three; def self.y; 4; end; end\n")

    write("test/first_test.rb", <<~RUBY)
      class FirstAlphaTest < Minitest::Test
        def test_a; assert_equal 1, One.a; end
      end
      class FirstOmegaTest < Minitest::Test
        def test_b; assert_equal 4, Three.y; end
      end
    RUBY
    write("test/second_test.rb", <<~RUBY)
      class SecondMiddleTest < Minitest::Test
        def test_x; assert_equal 3, Two.x; end
      end
    RUBY

    output_dir = File.join(@root, "coverage")
    log, status = run_script(<<~RUBY)
      gem "minitest", #{MINITEST_VERSION.inspect}
      require "minitest/autorun"
      require "test_sieve/minitest/coverage_collector"

      TestSieve::Minitest::CoverageCollector.install!(
        output: #{output_dir.inspect},
        root: Dir.pwd,
        commit: #{("a" * 40).inspect}
      )

      require_relative "app/one"
      require_relative "app/two"
      require_relative "app/three"
      require_relative "test/first_test"
      require_relative "test/second_test"

      [FirstAlphaTest, SecondMiddleTest, FirstOmegaTest].each do |klass|
        klass.define_singleton_method(:test_order) { :alpha }
      end
      Minitest.singleton_class.prepend(Module.new {
        def __run(reporter, options)
          [FirstAlphaTest, SecondMiddleTest, FirstOmegaTest].each { |k| k.run(reporter, options) }
        end
      })
    RUBY
    assert status.success?, log

    files = coverage_files(output_dir)
    assert_equal 1, files.size, files.inspect
    payload = JSON.parse(File.read(files.first))
    assert_equal ["app/one.rb", "app/three.rb"], payload.dig("tests", "test/first_test.rb")
    assert_equal ["app/two.rb"], payload.dig("tests", "test/second_test.rb")
  end

  def test_degrades_when_coverage_running_without_lines_mode
    write("app/alpha.rb", "module Alpha; def self.call; 1; end; end\n")
    write("test/alpha_test.rb", "class AlphaTest < Minitest::Test; def test_a; assert_equal 1, Alpha.call; end; end\n")

    [
      ["Coverage.start", "before_require"],
      ["Coverage.start(branches: true)", "before_require"],
      ["Coverage.start(branches: true)", "after_install"]
    ].each_with_index do |(start_call, timing), idx|
      output_dir = File.join(@root, "no-lines-#{idx}")
      pre_require = timing == "before_require" ? 'require_relative "app/alpha"' : ""
      post_require = timing == "after_install" ? 'require_relative "app/alpha"' : ""

      log, status = run_script(<<~RUBY)
        gem "minitest", #{MINITEST_VERSION.inspect}
        require "minitest/autorun"
        require "coverage"
        #{start_call}
        #{pre_require}
        require "test_sieve/minitest/coverage_collector"

        TestSieve::Minitest::CoverageCollector.install!(
          output: #{output_dir.inspect},
          root: Dir.pwd,
          commit: #{("a" * 40).inspect}
        )

        #{post_require}
        require_relative "test/alpha_test"
      RUBY
      assert status.success?, log
      assert_includes log, ":lines"
      assert_empty coverage_files(output_dir)
    end
  end

  def test_concurrent_threads_disable_attribution_once_without_failing_tests
    write("app/one.rb", "module One; def self.val; 1; end; end\n")
    write("app/two.rb", "module Two; def self.val; 2; end; end\n")
    write("test/one_test.rb", "class OneTest < Minitest::Test; def test_one; assert_equal 1, One.val; end; end\n")
    write("test/two_test.rb", "class TwoTest < Minitest::Test; def test_two; assert_equal 2, Two.val; end; end\n")

    output_dir = File.join(@root, "cov-threaded")
    log, status = run_script(<<~RUBY)
      gem "minitest", #{MINITEST_VERSION.inspect}
      require "minitest"
      require "test_sieve/minitest/coverage_collector"

      TestSieve::Minitest::CoverageCollector.install!(
        output: #{output_dir.inspect},
        root: Dir.pwd,
        commit: #{("a" * 40).inspect}
      )

      require_relative "app/one"
      require_relative "app/two"
      require_relative "test/one_test"
      require_relative "test/two_test"

      entered = Queue.new
      proceed = Queue.new

      OneTest.define_method(:test_one) do
        entered << true
        proceed.pop
        assert_equal 1, One.val
      end

      Minitest.reporter = Minitest::CompositeReporter.new
      TestSieve::Minitest::CoverageCollector.minitest_plugin_init({})
      Minitest.reporter.start

      t1 = Thread.new { OneTest.new("test_one").run }
      entered.pop
      t2 = Thread.new { TwoTest.new("test_two").run }
      t2.join
      proceed << true
      t1.join

      Minitest.reporter.report
    RUBY
    assert status.success?, log
    assert_equal 1, log.scan(/concurrent test threads/).size, log
    assert_empty coverage_files(output_dir)
  end

  def test_degrades_safely_when_coverage_is_unavailable_without_hiding_failures
    log, status = run_script(<<~RUBY)
      gem "minitest", #{MINITEST_VERSION.inspect}
      require "minitest/autorun"
      require "coverage"
      def Coverage.start(**)
        raise "coverage unsupported"
      end
      require "test_sieve/minitest/coverage_collector"

      output = File.join(Dir.pwd, "coverage")
      TestSieve::Minitest::CoverageCollector.install!(
        output: output,
        root: Dir.pwd,
        commit: #{("a" * 40).inspect}
      )

      class UnavailableCoverageTest < Minitest::Test
        def test_failure_is_preserved
          flunk "real failure"
        end
      end
    RUBY
    refute status.success?, log
    assert_includes log, "real failure"
    assert_includes log, "TestSieve::Minitest::CoverageCollector"
  end

  def test_allows_nil_commit_when_writing_recording
    write("app/alpha.rb", "module Alpha; def self.call; 1; end; end\n")
    write("test/alpha_test.rb", "class AlphaTest < Minitest::Test; def test_a; assert_equal 1, Alpha.call; end; end\n")

    output_dir = File.join(@root, "coverage")
    log, status = run_script(<<~RUBY)
      gem "minitest", #{MINITEST_VERSION.inspect}
      require "minitest/autorun"
      require "test_sieve/minitest/coverage_collector"

      TestSieve::Minitest::CoverageCollector.install!(
        output: #{output_dir.inspect},
        root: Dir.pwd,
        commit: nil
      )

      require_relative "app/alpha"
      require_relative "test/alpha_test"
    RUBY
    assert status.success?, log

    files = coverage_files(output_dir)
    assert_equal 1, files.size, files.inspect
    payload = JSON.parse(File.read(files.first))
    assert_nil payload.fetch("commit")
    assert_equal ["app/alpha.rb"], payload.dig("tests", "test/alpha_test.rb")
  end

  private

  def coverage_files(dir)
    Dir.glob(File.join(dir, "coverage-*.json")).sort
  end

  def write(path, content)
    absolute = File.join(@root, path)
    FileUtils.mkdir_p(File.dirname(absolute))
    File.write(absolute, content)
  end

  def run_script(code, env: {})
    File.write(File.join(@root, "run.rb"), code)
    Open3.capture2e(
      { "RUBYOPT" => nil, "BUNDLE_GEMFILE" => nil, "MT_NO_PLUGINS" => "1" }.merge(env),
      RbConfig.ruby, "-I", LIB_DIR, "run.rb",
      chdir: @root
    )
  end
end
