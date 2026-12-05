# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "yaml"
require_relative "../lib/test_sieve"
require_relative "../lib/test_sieve/rails"

class SelectorCoverageIndexTest < Minitest::Test
  def setup
    @root = Dir.mktmpdir("selector-coverage-index")
    git("init", "-q")
    git("config", "user.email", "test@example.invalid")
    git("config", "user.name", "Test")

    write("app/models/order.rb", "class Order; end\n")
    write("app/models/user.rb", "class User; end\n")
    write("app/assets/stylesheets/app.css", "body {}\n")
    write("Gemfile.lock", "lock\n")
    write("test/models/order_test.rb", "class OrderTest; end\n")
    write("test/models/user_test.rb", "class UserTest; end\n")
    write("test/system/checkout_test.rb", "class CheckoutTest; end\n")
    write("test/system/theme_test.rb", "class ThemeTest; end\n")

    @manifest = {
      "version" => 1,
      "default" => "full_suite",
      "broad_changes" => [
        { "pattern" => "config/routes.rb", "reason" => "Routing affects all endpoints" }
      ],
      "owners" => {
        "theme" => {
          "sources" => ["app/assets/stylesheets/app.css"],
          "inputs" => [],
          "notes" => "Manual CSS override",
          "tests" => { "unit" => ["test/models/user_test.rb"], "system" => ["test/system/theme_test.rb"] }
        }
      }
    }
    write("config/routes.rb", "# routes\n")
    write(".gitignore", "coverage-index.json\nmissing-index.json\ncorrupt-index.json\n")
    write("test_ownership.yml", YAML.dump(@manifest))
    @base = commit

    @index_path = File.join(@root, "coverage-index.json")
    @index = TestSieve::CoverageIndex.new(
      commit: @base,
      sources: {
        "app/models/order.rb" => ["test/models/order_test.rb", "test/system/checkout_test.rb", "test/models/deleted_test.rb"],
        "app/models/user.rb" => ["test/models/user_test.rb"]
      }
    )
    @index.write(@index_path)
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_nil_coverage_index_preserves_existing_report_shape
    write("app/assets/stylesheets/app.css", "body { color: red; }\n")
    head = commit

    result = select(head: head, coverage_index: nil)
    assert_equal "selected", result["mode"]
    refute result.key?("coverage_index_commit")
  end

  def test_coverage_index_hit_selects_existing_tests_and_filters_deleted_tests
    write("app/models/order.rb", "class Order; def total; 1; end; end\n")
    head = commit

    result = select(head: head, coverage_index: @index_path)
    assert_equal "selected", result["mode"]
    assert_equal [], result["reasons"]
    assert_equal @base, result["coverage_index_commit"]
    assert_equal ["test/models/order_test.rb"], result["unit_files"]
    assert_equal ["test/system/checkout_test.rb"], result["system_files"]
  end

  def test_added_or_edited_test_file_is_selected_directly
    write("test/models/brand_new_test.rb", "class BrandNewTest; end\n")
    write("test/models/order_test.rb", "# edited\n")
    head = commit

    result = select(head: head, coverage_index: @index)
    assert_equal "selected", result["mode"]
    assert_equal [], result["reasons"]
    assert_equal ["test/models/brand_new_test.rb", "test/models/order_test.rb"], result["unit_files"]
    assert_equal [], result["system_files"]
  end

  def test_unions_coverage_index_and_manual_ownership_entries
    File.write(@index_path, JSON.pretty_generate(
      "version" => 1,
      "commit" => @base,
      "sources" => {
        "app/assets/stylesheets/app.css" => ["test/system/checkout_test.rb"]
      }
    ))
    write("app/assets/stylesheets/app.css", "body { margin: 0; }\n")
    head = commit

    result = select(head: head, coverage_index: @index_path)
    assert_equal "selected", result["mode"]
    assert_equal ["theme"], result["affected_owners"]
    assert_equal ["test/models/user_test.rb"], result["unit_files"]
    assert_equal ["test/system/checkout_test.rb", "test/system/theme_test.rb"], result["system_files"]
  end

  def test_broad_changes_ownership_rules_unsafe_path_and_empty_diff_still_force_full
    # broad_changes
    write("config/routes.rb", "# changed routes\n")
    write("app/models/order.rb", "# also order\n")
    head = commit
    broad = select(head: head, coverage_index: @index)
    assert_equal "full", broad["mode"]
    assert_includes broad["reasons"], "broad_path:config/routes.rb:Routing affects all endpoints"

    # ownership_rules_changed
    git("checkout", "-q", @base)
    write("Gemfile.lock", "updated\n")
    head = commit
    rules = select(head: head, coverage_index: @index)
    assert_equal "full", rules["mode"]
    assert_includes rules["reasons"], "ownership_rules_changed"

    # empty_diff
    empty = select(head: @base, coverage_index: @index)
    assert_equal "full", empty["mode"]
    assert_includes empty["reasons"], "empty_diff"

    # unsafe_path
    git("checkout", "-q", @base)
    write("app/unsafe\n.rb", "# unsafe\n")
    head = commit
    unsafe = select(head: head, coverage_index: @index)
    assert_equal "full", unsafe["mode"]
    assert_includes unsafe["reasons"], "unsafe_path:#{"app/unsafe\n.rb".inspect}"
  end

  def test_unknown_non_test_path_falls_back_to_full
    write("app/models/order.rb", "# covered\n")
    write("app/services/untracked.rb", "class Untracked; end\n")
    head = commit

    result = select(head: head, coverage_index: @index)
    assert_equal "full", result["mode"]
    assert_includes result["reasons"], "unknown_path:app/services/untracked.rb"
    assert_equal @base, result["coverage_index_commit"]
  end

  def test_invalid_or_missing_coverage_index_falls_back_to_full
    write("app/models/order.rb", "# covered\n")
    head = commit

    [File.join(@root, "missing-index.json"), write_raw("corrupt-index.json", "{bad")].each do |bad_path|
      result = select(head: head, coverage_index: bad_path)
      assert_equal "full", result["mode"]
      assert_includes result["reasons"], "coverage_index_invalid"
      assert_nil result["coverage_index_commit"]
    end
  end

  def test_deleting_only_a_test_file_falls_back_to_full_with_empty_selection
    File.delete(File.join(@root, "test/models/order_test.rb"))
    head = commit

    result = select(head: head, coverage_index: @index)
    assert_equal "full", result["mode"]
    assert_equal ["empty_selection"], result["reasons"]
    assert_equal ["test/models/user_test.rb"], result["unit_files"]
    assert_equal ["test/system/checkout_test.rb", "test/system/theme_test.rb"], result["system_files"]
  end

  def test_broad_changes_matching_a_test_file_forces_full
    @manifest["broad_changes"] << { "pattern" => "test/models/*_test.rb", "reason" => "Model tests cover shared helpers" }
    write("test_ownership.yml", YAML.dump(@manifest))
    @base = commit

    write("test/models/order_test.rb", "class OrderTest; def test_x; end; end\n")
    head = commit

    result = select(head: head, coverage_index: @index)
    assert_equal "full", result["mode"]
    assert_includes result["reasons"], "broad_path:test/models/order_test.rb:Model tests cover shared helpers"
  end

  def test_missing_test_ownership_manifest_falls_back_to_full_with_coverage_index
    File.delete(File.join(@root, "test_ownership.yml"))
    write("app/models/order.rb", "# covered\n")
    head = commit

    result = select(head: head, coverage_index: @index)
    assert_equal "full", result["mode"]
    assert_includes result["reasons"], "head_policy_invalid"
    assert_equal @base, result["coverage_index_commit"]
  end

  def test_requiring_selector_standalone_loads_coverage_index
    output, status = Open3.capture2e(
      { "RUBYOPT" => nil, "BUNDLE_GEMFILE" => nil },
      RbConfig.ruby, "-I", File.expand_path("../lib", __dir__),
      "-rtest_sieve/selector", "-e", "puts TestSieve::CoverageIndex.name"
    )
    assert status.success?, output
    assert_equal "TestSieve::CoverageIndex\n", output
  end

  private

  def select(head:, coverage_index:)
    TestSieve::Selector.new(
      root: @root,
      base: @base,
      head: head,
      comparison: "push",
      policy: TestSieve::Rails.policy,
      coverage_index: coverage_index
    ).call
  end

  def write(path, content)
    absolute = File.join(@root, path)
    FileUtils.mkdir_p(File.dirname(absolute))
    File.write(absolute, content)
  end

  def write_raw(path, content)
    write(path, content)
    File.join(@root, path)
  end

  def git(*args)
    output, error, status = Open3.capture3("git", *args, chdir: @root)
    raise error unless status.success?

    output.strip
  end

  def commit
    git("add", ".")
    git("commit", "-qm", "snapshot")
    git("rev-parse", "HEAD")
  end
end
