# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "securerandom"

module TestSieve
  module CoverageValidation
    SHA_PATTERN = /\A[0-9a-f]{40}\z/

    class DuplicateKeyError < StandardError; end

    # JSON otherwise silently replaces conflicting keys with the last value.
    class UniqueObject < Hash
      def []=(key, value)
        raise DuplicateKeyError, "duplicate JSON key: #{key}" if key?(key)

        super
      end
    end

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

    def validate_string_map!(mapping, label:, error_class:)
      raise error_class, "#{label} must be a JSON object" unless mapping.is_a?(Hash)

      mapping.each do |key, values|
        raise error_class, "#{label} key must be a safe canonical relative path: #{key.inspect}" unless safe_relative_path?(key)
        raise error_class, "#{label}[#{key.inspect}] must be an array" unless values.is_a?(Array)

        values.each do |entry|
          unless safe_relative_path?(entry)
            raise error_class, "#{label}[#{key.inspect}] contains invalid path: #{entry.inspect}"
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

    def read_json(path, error_class:)
      raise error_class, "coverage path must be a nonempty string" unless nonempty_string?(path) && !path.include?("\0")

      content = File.binread(path).force_encoding(Encoding::UTF_8)
      raise error_class, "coverage file contains invalid UTF-8" unless content.valid_encoding?

      JSON.parse(content, object_class: UniqueObject)
    rescue DuplicateKeyError, JSON::ParserError, SystemCallError, EncodingError => error
      raise error_class, error.message
    end

    def validate_header!(data, version:, expected_commit: nil, error_class:)
      raise error_class, "coverage data must be a JSON object" unless data.is_a?(Hash)
      raise error_class, "coverage version must be #{version}" unless data["version"] == version

      commit = data["commit"]
      raise error_class, "coverage commit must be a 40-character lowercase hex SHA" unless valid_commit?(commit)
      if expected_commit && commit != expected_commit
        raise error_class, "coverage commit #{commit.inspect} does not match expected #{expected_commit.inspect}"
      end
    end

    def write_atomic(path, content, error_class:)
      raise error_class, "output path must be a nonempty string" unless nonempty_string?(path) && !path.include?("\0")

      FileUtils.mkdir_p(File.dirname(path))
      temp = "#{path}.tmp.#{Process.pid}.#{Thread.current.object_id}.#{SecureRandom.hex(4)}"
      File.write(temp, content)
      File.rename(temp, path)
    rescue SystemCallError, EncodingError => error
      raise error_class, error.message
    ensure
      begin
        File.delete(temp) if temp && File.exist?(temp)
      rescue SystemCallError
        nil
      end
    end
  end
end
