# frozen_string_literal: true

require_relative "coverage_validation"

module TestSieve
  class CoverageIndex
    class Invalid < StandardError; end

    VERSION = 1

    extend CoverageValidation
    include CoverageValidation

    attr_reader :version, :commit, :sources

    def self.merge(inputs, commit:)
      require_relative "coverage_recording"
      list = Array(inputs)
      raise Invalid, "no coverage files provided" if list.empty?
      raise Invalid, "commit must be a 40-character lowercase hex SHA" unless valid_commit?(commit)

      inverted = Hash.new { |hash, key| hash[key] = [] }
      list.each do |input|
        recording = coerce_recording(input, expected_commit: commit)
        recording.tests.each do |test_file, source_files|
          source_files.each { |source_file| inverted[source_file] << test_file }
        end
      end

      new(version: VERSION, commit: commit, sources: inverted)
    end

    def self.load(path)
      data = read_json(path, error_class: Invalid)
      validate_header!(data, version: VERSION, error_class: Invalid)
      new(version: VERSION, commit: data.fetch("commit"), sources: data["sources"])
    end

    def initialize(version: VERSION, commit:, sources:)
      raise Invalid, "unsupported coverage index version: #{version.inspect}" unless version == VERSION
      raise Invalid, "commit must be a 40-character lowercase hex SHA" unless valid_commit?(commit)

      validated = validate_string_map!(sources, label: "sources", error_class: Invalid)
      @version = version
      @commit = commit
      @sources = canonicalize_map(validated)
    end

    def tests_for(source_path)
      @sources.fetch(source_path, []).dup
    end

    def to_h
      {
        "version" => @version,
        "commit" => @commit,
        "sources" => @sources.transform_values(&:dup)
      }
    end

    def to_json(*_args)
      JSON.pretty_generate(to_h)
    end

    def write(path)
      write_atomic(path, "#{to_json}\n", error_class: Invalid)
      self
    end

    def self.coerce_recording(input, expected_commit:)
      return CoverageRecording.load(input, expected_commit: expected_commit) unless input.is_a?(CoverageRecording)

      raise Invalid, "coverage commit must be a 40-character lowercase hex SHA" unless valid_commit?(input.commit)
      if input.commit != expected_commit
        raise Invalid, "coverage commit #{input.commit.inspect} does not match expected #{expected_commit.inspect}"
      end

      input
    end
    private_class_method :coerce_recording
  end
end
