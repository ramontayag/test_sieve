# frozen_string_literal: true

require "fileutils"
require "json"

module TestSieve
  class CoverageIndex
    class Invalid < StandardError; end

    VERSION = 1

    attr_reader :version, :commit, :sources

    def self.merge(paths, commit:)
      list = Array(paths)
      raise Invalid, "no coverage files provided" if list.empty?
      raise Invalid, "commit must be a nonempty string" unless nonempty_string?(commit)

      inverted = Hash.new { |hash, key| hash[key] = [] }
      list.each do |path|
        data = read_json(path)
        validate_header!(data, expected_commit: commit)
        tests = validate_string_map!(data["tests"], label: "tests")
        tests.each do |test_file, source_files|
          source_files.each { |source_file| inverted[source_file] << test_file }
        end
      end

      new(version: VERSION, commit: commit, sources: canonicalize_map(inverted))
    end

    def self.load(path)
      data = read_json(path)
      validate_header!(data)
      sources = validate_string_map!(data["sources"], label: "sources")
      new(version: VERSION, commit: data.fetch("commit"), sources: canonicalize_map(sources))
    end

    def initialize(version: VERSION, commit:, sources:)
      raise Invalid, "unsupported coverage index version: #{version.inspect}" unless version == VERSION
      raise Invalid, "commit must be a nonempty string" unless self.class.send(:nonempty_string?, commit)

      @version = version
      @commit = commit
      @sources = self.class.send(:canonicalize_map, sources)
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
      raise Invalid, "output path must be a nonempty string" unless self.class.send(:nonempty_string?, path)

      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "#{to_json}\n")
      self
    rescue SystemCallError => error
      raise Invalid, error.message
    end

    def self.read_json(path)
      raise Invalid, "coverage path must be a nonempty string" unless nonempty_string?(path)

      JSON.parse(File.read(path))
    rescue JSON::ParserError, SystemCallError => error
      raise Invalid, error.message
    end
    private_class_method :read_json

    def self.validate_header!(data, expected_commit: nil)
      raise Invalid, "coverage data must be a JSON object" unless data.is_a?(Hash)
      raise Invalid, "coverage version must be #{VERSION}" unless data["version"] == VERSION

      commit = data["commit"]
      raise Invalid, "coverage commit must be a nonempty string" unless nonempty_string?(commit)
      if expected_commit && commit != expected_commit
        raise Invalid, "coverage commit #{commit.inspect} does not match expected #{expected_commit.inspect}"
      end
    end
    private_class_method :validate_header!

    def self.validate_string_map!(mapping, label:)
      raise Invalid, "#{label} must be a JSON object" unless mapping.is_a?(Hash)

      mapping.each do |key, values|
        raise Invalid, "#{label} key must be a nonempty string" unless nonempty_string?(key)
        raise Invalid, "#{label}[#{key.inspect}] must be an array" unless values.is_a?(Array)
        unless values.all? { |entry| nonempty_string?(entry) }
          raise Invalid, "#{label}[#{key.inspect}] must contain only nonempty strings"
        end
      end
      mapping
    end
    private_class_method :validate_string_map!

    def self.canonicalize_map(mapping)
      mapping.keys.sort.each_with_object({}) do |key, out|
        out[key] = mapping.fetch(key).uniq.sort
      end
    end
    private_class_method :canonicalize_map

    def self.nonempty_string?(value)
      value.is_a?(String) && !value.strip.empty?
    end
    private_class_method :nonempty_string?
  end
end
