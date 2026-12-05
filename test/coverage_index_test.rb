# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "json"
require "tmpdir"
require_relative "../lib/test_sieve"

class CoverageIndexTest < Minitest::Test
  COMMIT = "a" * 40

  def setup
    @root = Dir.mktmpdir("coverage-index")
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_merge_inverts_dedupes_and_sorts_across_multiple_files
    worker1 = write_collector("worker1.json", tests: {
      "test/system/foo_test.rb" => ["app/models/foo.rb", "app/models/bar.rb"],
      "test/models/bar_test.rb" => ["app/models/bar.rb"]
    })
    worker2 = write_collector("worker2.json", tests: {
      "test/models/foo_test.rb" => ["app/models/foo.rb"],
      "test/system/foo_test.rb" => ["app/models/foo.rb"],
      "test/empty_test.rb" => []
    })

    index = TestSieve::CoverageIndex.merge([worker1, worker2], commit: COMMIT)

    expected = {
      "version" => 1,
      "commit" => COMMIT,
      "sources" => {
        "app/models/bar.rb" => ["test/models/bar_test.rb", "test/system/foo_test.rb"],
        "app/models/foo.rb" => ["test/models/foo_test.rb", "test/system/foo_test.rb"]
      }
    }
    assert_equal expected, index.to_h
    assert_equal expected, JSON.parse(index.to_json)
    assert_equal ["test/models/foo_test.rb", "test/system/foo_test.rb"], index.tests_for("app/models/foo.rb")
    assert_equal [], index.tests_for("app/models/missing.rb")

    returned = index.tests_for("app/models/foo.rb")
    returned << "mutated"
    assert_equal ["test/models/foo_test.rb", "test/system/foo_test.rb"], index.tests_for("app/models/foo.rb")
  end

  def test_write_and_load_roundtrip
    worker = write_collector("worker.json", tests: {
      "test/models/foo_test.rb" => ["app/models/foo.rb"]
    })
    index = TestSieve::CoverageIndex.merge([worker], commit: COMMIT)

    output = File.join(@root, "nested/coverage-index.json")
    index.write(output)
    loaded = TestSieve::CoverageIndex.load(output)

    assert_equal index.to_h, loaded.to_h
    assert_equal COMMIT, loaded.commit
    assert_equal ["test/models/foo_test.rb"], loaded.tests_for("app/models/foo.rb")
  end

  def test_merge_allows_empty_tests_map
    worker = write_collector("empty.json", tests: {})
    index = TestSieve::CoverageIndex.merge([worker], commit: COMMIT)

    assert_equal({ "version" => 1, "commit" => COMMIT, "sources" => {} }, index.to_h)
  end

  def test_merge_accepts_coverage_recording_instances_and_validates_their_commits
    rec1 = TestSieve::CoverageRecording.new(commit: COMMIT, tests: { "test/a_test.rb" => ["app/a.rb"] })
    rec2 = TestSieve::CoverageRecording.new(commit: COMMIT, tests: { "test/b_test.rb" => ["app/a.rb"] })

    index = TestSieve::CoverageIndex.merge([rec1, rec2], commit: COMMIT)
    assert_equal ["test/a_test.rb", "test/b_test.rb"], index.tests_for("app/a.rb")

    local_rec = TestSieve::CoverageRecording.new(commit: nil, tests: { "test/a_test.rb" => ["app/a.rb"] })
    assert_raises(TestSieve::CoverageIndex::Invalid) do
      TestSieve::CoverageIndex.merge([local_rec], commit: COMMIT)
    end

    other_rec = TestSieve::CoverageRecording.new(commit: "b" * 40, tests: { "test/a_test.rb" => ["app/a.rb"] })
    assert_raises(TestSieve::CoverageIndex::Invalid) do
      TestSieve::CoverageIndex.merge([other_rec], commit: COMMIT)
    end
  end

  def test_initialize_validates_version_commit_and_sources
    assert_raises(TestSieve::CoverageIndex::Invalid) do
      TestSieve::CoverageIndex.new(version: 2, commit: COMMIT, sources: {})
    end
    ["", nil, "abc", "A" * 40, "g" * 40].each do |bad_commit|
      assert_raises(TestSieve::CoverageIndex::Invalid) do
        TestSieve::CoverageIndex.new(commit: bad_commit, sources: {})
      end
    end
    [nil, "not-a-hash", [], { "app/a.rb" => "not-an-array" }, { "app/a.rb" => [123] }].each do |bad_sources|
      assert_raises(TestSieve::CoverageIndex::Invalid) do
        TestSieve::CoverageIndex.new(commit: COMMIT, sources: bad_sources)
      end
    end
    unsafe_paths.each do |bad_path|
      assert_raises(TestSieve::CoverageIndex::Invalid) do
        TestSieve::CoverageIndex.new(commit: COMMIT, sources: { bad_path => ["test/a_test.rb"] })
      end
      assert_raises(TestSieve::CoverageIndex::Invalid) do
        TestSieve::CoverageIndex.new(commit: COMMIT, sources: { "app/a.rb" => [bad_path] })
      end
    end
  end

  def test_merge_rejects_empty_missing_corrupt_mismatched_and_invalid_inputs
    assert_raises(TestSieve::CoverageIndex::Invalid) do
      TestSieve::CoverageIndex.merge([], commit: COMMIT)
    end
    ["", "abc", "A" * 40, "g" * 40].each do |bad_commit|
      assert_raises(TestSieve::CoverageIndex::Invalid) do
        TestSieve::CoverageIndex.merge([write_collector("ok.json", tests: {})], commit: bad_commit)
      end
    end
    assert_raises(TestSieve::CoverageIndex::Invalid) do
      TestSieve::CoverageIndex.merge([File.join(@root, "missing.json")], commit: COMMIT)
    end

    empty_file = File.join(@root, "empty_file.json")
    File.write(empty_file, "")
    assert_raises(TestSieve::CoverageIndex::Invalid) do
      TestSieve::CoverageIndex.merge([empty_file], commit: COMMIT)
    end

    corrupt = File.join(@root, "corrupt.json")
    File.write(corrupt, "{bad json")
    assert_raises(TestSieve::CoverageIndex::Invalid) do
      TestSieve::CoverageIndex.merge([corrupt], commit: COMMIT)
    end

    invalid_utf8 = File.join(@root, "invalid_utf8.json")
    File.binwrite(invalid_utf8, "{\"version\":1,\"commit\":\"#{COMMIT}\",\"tests\":{\"test/a_test.rb\":[\"\xff\"]}}".b)
    assert_raises(TestSieve::CoverageIndex::Invalid) do
      TestSieve::CoverageIndex.merge([invalid_utf8], commit: COMMIT)
    end

    dup_keys = File.join(@root, "dup_keys.json")
    File.write(dup_keys, "{\"version\":1,\"commit\":\"#{COMMIT}\",\"tests\":{\"test/a_test.rb\":[\"app/a.rb\"],\"test/a_test.rb\":[\"app/b.rb\"]}}")
    assert_raises(TestSieve::CoverageIndex::Invalid) do
      TestSieve::CoverageIndex.merge([dup_keys], commit: COMMIT)
    end

    wrong_version = write_collector("v2.json", version: 2, tests: {})
    assert_raises(TestSieve::CoverageIndex::Invalid) do
      TestSieve::CoverageIndex.merge([wrong_version], commit: COMMIT)
    end

    wrong_commit = write_collector("other_commit.json", commit: "b" * 40, tests: {})
    assert_raises(TestSieve::CoverageIndex::Invalid) do
      TestSieve::CoverageIndex.merge([wrong_commit], commit: COMMIT)
    end

    bad_tests = write_collector("bad_tests.json", tests: ["not-a-hash"])
    assert_raises(TestSieve::CoverageIndex::Invalid) do
      TestSieve::CoverageIndex.merge([bad_tests], commit: COMMIT)
    end

    bad_sources = write_collector("bad_sources.json", tests: { "test/a_test.rb" => "not-an-array" })
    assert_raises(TestSieve::CoverageIndex::Invalid) do
      TestSieve::CoverageIndex.merge([bad_sources], commit: COMMIT)
    end

    unsafe_paths.each_with_index do |bad_path, idx|
      bad_test_key = write_collector("unsafe-test-#{idx}.json", tests: { bad_path => ["app/a.rb"] })
      assert_raises(TestSieve::CoverageIndex::Invalid) do
        TestSieve::CoverageIndex.merge([bad_test_key], commit: COMMIT)
      end

      bad_source_entry = write_collector("unsafe-src-#{idx}.json", tests: { "test/a_test.rb" => [bad_path] })
      assert_raises(TestSieve::CoverageIndex::Invalid) do
        TestSieve::CoverageIndex.merge([bad_source_entry], commit: COMMIT)
      end
    end
  end

  def test_load_rejects_missing_corrupt_duplicate_keys_and_unsafe_paths
    assert_raises(TestSieve::CoverageIndex::Invalid) { TestSieve::CoverageIndex.load(nil) }
    assert_raises(TestSieve::CoverageIndex::Invalid) { TestSieve::CoverageIndex.load("") }
    assert_raises(TestSieve::CoverageIndex::Invalid) { TestSieve::CoverageIndex.load(File.join(@root, "absent.json")) }

    invalid_utf8 = File.join(@root, "load_invalid_utf8.json")
    File.binwrite(invalid_utf8, "{\"version\":1,\"commit\":\"#{COMMIT}\",\"sources\":{\"app/a.rb\":[\"\xff\"]}}".b)
    assert_raises(TestSieve::CoverageIndex::Invalid) { TestSieve::CoverageIndex.load(invalid_utf8) }

    cases = [
      "{bad json",
      "{\"version\":1,\"commit\":\"#{COMMIT}\",\"sources\":{\"app/a.rb\":[\"test/a_test.rb\"],\"app/a.rb\":[\"test/b_test.rb\"]}}",
      JSON.generate("version" => 2, "commit" => COMMIT, "sources" => {}),
      JSON.generate("version" => 1, "commit" => "", "sources" => {}),
      JSON.generate("version" => 1, "commit" => "not-a-sha", "sources" => {}),
      JSON.generate("version" => 1, "commit" => "A" * 40, "sources" => {}),
      JSON.generate("version" => 1, "commit" => COMMIT, "sources" => []),
      JSON.generate("version" => 1, "commit" => COMMIT, "sources" => { "app/a.rb" => "not-array" }),
      JSON.generate("version" => 1, "commit" => COMMIT, "sources" => { "app/a.rb" => [123] })
    ] + unsafe_paths.flat_map do |bad_path|
      [
        JSON.generate("version" => 1, "commit" => COMMIT, "sources" => { bad_path => ["test/a_test.rb"] }),
        JSON.generate("version" => 1, "commit" => COMMIT, "sources" => { "app/a.rb" => [bad_path] })
      ]
    end

    cases.each_with_index do |content, idx|
      path = File.join(@root, "invalid-#{idx}.json")
      File.write(path, content)
      assert_raises(TestSieve::CoverageIndex::Invalid, "case #{idx}: #{content}") { TestSieve::CoverageIndex.load(path) }
    end
  end

  def test_write_rejects_empty_and_unwritable_paths
    index = TestSieve::CoverageIndex.new(commit: COMMIT, sources: {})

    assert_raises(TestSieve::CoverageIndex::Invalid) { index.write(nil) }
    assert_raises(TestSieve::CoverageIndex::Invalid) { index.write("") }

    blocker = File.join(@root, "blocker")
    File.write(blocker, "file")
    assert_raises(TestSieve::CoverageIndex::Invalid) { index.write(File.join(blocker, "index.json")) }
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

  def write_collector(name, version: 1, commit: COMMIT, tests: {})
    path = File.join(@root, name)
    File.write(path, JSON.generate("version" => version, "commit" => commit, "pid" => 123, "ruby" => RUBY_VERSION, "tests" => tests))
    path
  end
end
