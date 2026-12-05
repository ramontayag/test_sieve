# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"

module TestSieve
  class CoverageIndex
    class Invalid < StandardError; end

    VERSION = 1
    SHA_PATTERN = /\A[0-9a-f]{40}\z/

    # JSON otherwise silently replaces conflicting keys with the last value.
    class UniqueObject < Hash
      def []=(key, value)
        raise Invalid, "duplicate JSON key: #{key}" if key?(key)

        super
      end
    end

    module Helpers
      private

      def nonempty_string?(value)
        value.is_a?(String) && value.valid_encoding? && !value.strip.empty?
      end

      def valid_commit?(value)
        value.is_a?(String) && value.valid_encoding? && value.match?(SHA_PATTERN)
      end

      def safe_relative_path?(value)
        return false unless nonempty_string?(value)
        return false if value == "." || value.match?(/[[:cntrl:]]/)

        pathname = Pathname.new(value)
        !pathname.absolute? && !value.split("/").include?("..") && pathname.cleanpath.to_s == value
      end

      def validate_string_map!(mapping, label:)
        raise Invalid, "#{label} must be a JSON object" unless mapping.is_a?(Hash)

        mapping.each do |key, values|
          raise Invalid, "#{label} key must be a safe canonical relative path: #{key.inspect}" unless safe_relative_path?(key)
          raise Invalid, "#{label}[#{key.inspect}] must be an array" unless values.is_a?(Array)

          values.each do |entry|
            unless safe_relative_path?(entry)
              raise Invalid, "#{label}[#{key.inspect}] contains invalid path: #{entry.inspect}"
            end
          end
        end
        mapping
      end

      def canonicalize_map(mapping)
        mapping.keys.sort.each_with_object({}) do |key, out|
          out[key] = mapping.fetch(key).uniq.sort
        end
      end
    end
    private_constant :Helpers

    extend Helpers
    include Helpers

    attr_reader :version, :commit, :sources

    def self.merge(paths, commit:)
      list = Array(paths)
      raise Invalid, "no coverage files provided" if list.empty?
      raise Invalid, "commit must be a 40-character lowercase hex SHA" unless valid_commit?(commit)

      inverted = Hash.new { |hash, key| hash[key] = [] }
      list.each do |path|
        data = read_json(path)
        validate_header!(data, expected_commit: commit)
        tests = validate_string_map!(data["tests"], label: "tests")
        tests.each do |test_file, source_files|
          source_files.each { |source_file| inverted[source_file] << test_file }
        end
      end

      new(version: VERSION, commit: commit, sources: inverted)
    end

    def self.load(path)
      data = read_json(path)
      validate_header!(data)
      new(version: VERSION, commit: data.fetch("commit"), sources: data["sources"])
    end

    def initialize(version: VERSION, commit:, sources:)
      raise Invalid, "unsupported coverage index version: #{version.inspect}" unless version == VERSION
      raise Invalid, "commit must be a 40-character lowercase hex SHA" unless valid_commit?(commit)

      validated = validate_string_map!(sources, label: "sources")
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
      raise Invalid, "output path must be a nonempty string" unless nonempty_string?(path) && !path.include?("\0")

      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "#{to_json}\n")
      self
    rescue SystemCallError, EncodingError => error
      raise Invalid, error.message
    end

    def self.read_json(path)
      raise Invalid, "coverage path must be a nonempty string" unless nonempty_string?(path) && !path.include?("\0")

      content = File.binread(path).force_encoding(Encoding::UTF_8)
      raise Invalid, "coverage file contains invalid UTF-8" unless content.valid_encoding?

      JSON.parse(content, object_class: UniqueObject)
    rescue JSON::ParserError, SystemCallError, EncodingError => error
      raise Invalid, error.message
    end
    private_class_method :read_json

    def self.validate_header!(data, expected_commit: nil)
      raise Invalid, "coverage data must be a JSON object" unless data.is_a?(Hash)
      raise Invalid, "coverage version must be #{VERSION}" unless data["version"] == VERSION

      commit = data["commit"]
      raise Invalid, "coverage commit must be a 40-character lowercase hex SHA" unless valid_commit?(commit)
      if expected_commit && commit != expected_commit
        raise Invalid, "coverage commit #{commit.inspect} does not match expected #{expected_commit.inspect}"
      end
    end
    private_class_method :validate_header!
  end
end
