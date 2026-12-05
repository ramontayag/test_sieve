# frozen_string_literal: true

require_relative "coverage_index"
require_relative "coverage_validation"

module TestSieve
  class CoverageRecording
    class Invalid < CoverageIndex::Invalid; end

    VERSION = 1

    extend CoverageValidation
    include CoverageValidation

    attr_reader :version, :commit, :pid, :ruby

    def self.load(path, expected_commit: nil)
      unless expected_commit.nil? || valid_commit?(expected_commit)
        raise Invalid, "expected commit must be a 40-character lowercase hex SHA"
      end

      data = read_json(path, error_class: Invalid)
      validate_header!(data, version: VERSION, expected_commit: expected_commit, error_class: Invalid)
      new(
        version: VERSION,
        commit: data.fetch("commit"),
        pid: data["pid"],
        ruby: data["ruby"],
        tests: data["tests"]
      )
    end

    def initialize(version: VERSION, commit: nil, pid: Process.pid, ruby: RUBY_VERSION, tests:)
      raise Invalid, "unsupported coverage recording version: #{version.inspect}" unless version == VERSION
      raise Invalid, "commit must be a 40-character lowercase hex SHA" unless commit.nil? || valid_commit?(commit)
      raise Invalid, "pid must be a positive integer" unless pid.nil? || (pid.is_a?(Integer) && pid.positive?)
      raise Invalid, "ruby must be a nonempty string" unless ruby.nil? || nonempty_string?(ruby)

      validated = validate_string_map!(tests, label: "tests", error_class: Invalid)
      @version = version
      @commit = commit
      @pid = pid
      @ruby = ruby
      @tests = canonicalize_map(validated)
    end

    def tests
      @tests.transform_values(&:dup)
    end

    def to_h
      {
        "version" => @version,
        "commit" => @commit,
        "pid" => @pid,
        "ruby" => @ruby,
        "tests" => tests
      }
    end

    def to_json(*_args)
      JSON.generate(to_h)
    end

    def write(path)
      write_atomic(path, "#{to_json}\n", error_class: Invalid)
      self
    end
  end
end
