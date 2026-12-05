# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "json"
require "tmpdir"
require_relative "../lib/test_sieve"

class CoverageRecordingTest < Minitest::Test
  COMMIT = "a" * 40

  def setup
    @root = Dir.mktmpdir("coverage-recording")
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_invalid_inherits_from_coverage_index_invalid
    assert_operator TestSieve::CoverageRecording::Invalid, :<, TestSieve::CoverageIndex::Invalid
  end

  def test_initialize_exposes_attributes_canonicalizes_tests_and_returns_defensive_copies
    recording = TestSieve::CoverageRecording.new(
      commit: COMMIT,
      pid: 42,
      ruby: "3.4.0",
      tests: {
        "test/zeta_test.rb" => ["app/b.rb", "app/a.rb", "app/b.rb"],
        "test/alpha_test.rb" => []
      }
    )

    assert_equal 1, recording.version
    assert_equal COMMIT, recording.commit
    assert_equal 42, recording.pid
    assert_equal "3.4.0", recording.ruby
    assert_equal %w[test/alpha_test.rb test/zeta_test.rb], recording.tests.keys
    assert_equal %w[app/a.rb app/b.rb], recording.tests.fetch("test/zeta_test.rb")

    recording.tests.fetch("test/zeta_test.rb") << "app/mutated.rb"
    assert_equal %w[app/a.rb app/b.rb], recording.tests.fetch("test/zeta_test.rb")

    expected = {
      "version" => 1,
      "commit" => COMMIT,
      "pid" => 42,
      "ruby" => "3.4.0",
      "tests" => {
        "test/alpha_test.rb" => [],
        "test/zeta_test.rb" => ["app/a.rb", "app/b.rb"]
      }
    }
    assert_equal expected, recording.to_h
    assert_equal expected, JSON.parse(recording.to_json)
  end

  def test_initialize_allows_nil_commit_and_defaults_pid_and_ruby
    recording = TestSieve::CoverageRecording.new(
      commit: nil,
      tests: { "test/foo_test.rb" => ["app/foo.rb"] }
    )

    assert_nil recording.commit
    assert_equal Process.pid, recording.pid
    assert_equal RUBY_VERSION, recording.ruby
    assert_nil JSON.parse(recording.to_json).fetch("commit")
  end

  def test_write_and_load_roundtrip_with_expected_commit
    recording = TestSieve::CoverageRecording.new(
      commit: COMMIT,
      pid: 123,
      ruby: RUBY_VERSION,
      tests: { "test/models/foo_test.rb" => ["app/models/foo.rb"] }
    )

    path = File.join(@root, "nested/coverage-123-abcd1234.json")
    assert_same recording, recording.write(path)
    assert_equal [path], Dir.glob(File.join(@root, "nested/*"))

    loaded = TestSieve::CoverageRecording.load(path, expected_commit: COMMIT)
    assert_equal recording.to_h, loaded.to_h
    assert_equal COMMIT, loaded.commit
    assert_equal 123, loaded.pid
    assert_equal RUBY_VERSION, loaded.ruby
  end

  def test_write_replaces_existing_file_and_cleans_up_temp_file_on_rename_failure
    path = File.join(@root, "coverage.json")
    original = TestSieve::CoverageRecording.new(
      commit: COMMIT,
      tests: { "test/original_test.rb" => ["app/original.rb"] }
    )
    original.write(path)

    replacement = TestSieve::CoverageRecording.new(
      commit: COMMIT,
      tests: { "test/new_test.rb" => ["app/new.rb"] }
    )
    replacement.write(path)

    assert_equal [path], Dir.glob(File.join(@root, "*"))
    assert_equal replacement.to_h, TestSieve::CoverageRecording.load(path).to_h

    dir_target = File.join(@root, "existing_dir")
    FileUtils.mkdir_p(File.join(dir_target, "keep"))
    assert_raises(TestSieve::CoverageRecording::Invalid) { replacement.write(dir_target) }
    assert_equal [dir_target, path].sort, Dir.glob(File.join(@root, "*")).sort
    assert File.directory?(File.join(dir_target, "keep"))
  end

  def test_initialize_rejects_invalid_fields_and_unsafe_paths
    assert_raises(TestSieve::CoverageRecording::Invalid) do
      TestSieve::CoverageRecording.new(version: 2, commit: COMMIT, tests: {})
    end
    ["", "abc", "A" * 40, "g" * 40].each do |bad_commit|
      assert_raises(TestSieve::CoverageRecording::Invalid) do
        TestSieve::CoverageRecording.new(commit: bad_commit, tests: {})
      end
    end
    [0, -1, "123", 1.5].each do |bad_pid|
      assert_raises(TestSieve::CoverageRecording::Invalid) do
        TestSieve::CoverageRecording.new(commit: COMMIT, pid: bad_pid, tests: {})
      end
    end
    ["", "   ", 123].each do |bad_ruby|
      assert_raises(TestSieve::CoverageRecording::Invalid) do
        TestSieve::CoverageRecording.new(commit: COMMIT, ruby: bad_ruby, tests: {})
      end
    end
    [nil, "not-a-hash", [], { "test/a_test.rb" => "not-an-array" }, { "test/a_test.rb" => [123] }].each do |bad_tests|
      assert_raises(TestSieve::CoverageRecording::Invalid) do
        TestSieve::CoverageRecording.new(commit: COMMIT, tests: bad_tests)
      end
    end
    unsafe_paths.each do |bad_path|
      assert_raises(TestSieve::CoverageRecording::Invalid) do
        TestSieve::CoverageRecording.new(commit: COMMIT, tests: { bad_path => ["app/a.rb"] })
      end
      assert_raises(TestSieve::CoverageRecording::Invalid) do
        TestSieve::CoverageRecording.new(commit: COMMIT, tests: { "test/a_test.rb" => [bad_path] })
      end
    end
  end

  def test_load_requires_valid_commit_expected_commit_and_valid_json_schema
    local_only = File.join(@root, "local.json")
    TestSieve::CoverageRecording.new(commit: nil, tests: { "test/a_test.rb" => ["app/a.rb"] }).write(local_only)

    error = assert_raises(TestSieve::CoverageRecording::Invalid) do
      TestSieve::CoverageRecording.load(local_only)
    end
    assert_kind_of TestSieve::CoverageIndex::Invalid, error

    valid_path = File.join(@root, "valid.json")
    TestSieve::CoverageRecording.new(commit: COMMIT, tests: {}).write(valid_path)
    assert_raises(TestSieve::CoverageRecording::Invalid) do
      TestSieve::CoverageRecording.load(valid_path, expected_commit: "b" * 40)
    end
    assert_raises(TestSieve::CoverageRecording::Invalid) do
      TestSieve::CoverageRecording.load(valid_path, expected_commit: "not-a-sha")
    end

    assert_raises(TestSieve::CoverageRecording::Invalid) { TestSieve::CoverageRecording.load(nil) }
    assert_raises(TestSieve::CoverageRecording::Invalid) { TestSieve::CoverageRecording.load("") }
    assert_raises(TestSieve::CoverageRecording::Invalid) { TestSieve::CoverageRecording.load("bad\0path") }
    assert_raises(TestSieve::CoverageRecording::Invalid) { TestSieve::CoverageRecording.load(File.join(@root, "absent.json")) }

    invalid_utf8 = File.join(@root, "invalid_utf8.json")
    File.binwrite(invalid_utf8, "{\"version\":1,\"commit\":\"#{COMMIT}\",\"tests\":{\"test/a_test.rb\":[\"\xff\"]}}".b)
    assert_raises(TestSieve::CoverageRecording::Invalid) { TestSieve::CoverageRecording.load(invalid_utf8) }

    cases = [
      "",
      "{bad json",
      "[]",
      "{\"version\":1,\"commit\":\"#{COMMIT}\",\"tests\":{\"test/a_test.rb\":[\"app/a.rb\"],\"test/a_test.rb\":[\"app/b.rb\"]}}",
      JSON.generate("version" => 2, "commit" => COMMIT, "pid" => 1, "ruby" => RUBY_VERSION, "tests" => {}),
      JSON.generate("version" => 1, "commit" => "", "pid" => 1, "ruby" => RUBY_VERSION, "tests" => {}),
      JSON.generate("version" => 1, "commit" => "not-a-sha", "pid" => 1, "ruby" => RUBY_VERSION, "tests" => {}),
      JSON.generate("version" => 1, "commit" => "A" * 40, "pid" => 1, "ruby" => RUBY_VERSION, "tests" => {}),
      JSON.generate("version" => 1, "commit" => COMMIT, "pid" => "bad", "ruby" => RUBY_VERSION, "tests" => {}),
      JSON.generate("version" => 1, "commit" => COMMIT, "pid" => 1, "ruby" => "", "tests" => {}),
      JSON.generate("version" => 1, "commit" => COMMIT, "tests" => []),
      JSON.generate("version" => 1, "commit" => COMMIT, "tests" => { "test/a_test.rb" => "not-array" }),
      JSON.generate("version" => 1, "commit" => COMMIT, "tests" => { "test/a_test.rb" => [123] })
    ] + unsafe_paths.flat_map do |bad_path|
      [
        JSON.generate("version" => 1, "commit" => COMMIT, "tests" => { bad_path => ["app/a.rb"] }),
        JSON.generate("version" => 1, "commit" => COMMIT, "tests" => { "test/a_test.rb" => [bad_path] })
      ]
    end

    cases.each_with_index do |content, idx|
      path = File.join(@root, "invalid-#{idx}.json")
      File.write(path, content)
      assert_raises(TestSieve::CoverageRecording::Invalid, "case #{idx}: #{content}") do
        TestSieve::CoverageRecording.load(path)
      end
    end
  end

  def test_write_rejects_empty_and_unwritable_paths
    recording = TestSieve::CoverageRecording.new(commit: COMMIT, tests: {})

    assert_raises(TestSieve::CoverageRecording::Invalid) { recording.write(nil) }
    assert_raises(TestSieve::CoverageRecording::Invalid) { recording.write("") }
    assert_raises(TestSieve::CoverageRecording::Invalid) { recording.write("bad\0path") }

    blocker = File.join(@root, "blocker")
    File.write(blocker, "file")
    assert_raises(TestSieve::CoverageRecording::Invalid) { recording.write(File.join(blocker, "recording.json")) }
  end

  private

  def unsafe_paths
    [
      "",
      "   ",
      ".",
      "/etc/passwd",
      "../app/a.rb",
      "app/../lib/a.rb",
      "./app/a.rb",
      "app//a.rb",
      "app/a.rb/",
      "app/a\n.rb",
      "app/a\0.rb"
    ]
  end
end
