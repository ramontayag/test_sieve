# frozen_string_literal: true

begin
  require "coverage"
  ::Coverage.start(lines: true, eval: true) unless ::Coverage.running?
rescue LoadError, StandardError => error
  warn "TestSieve: coverage preload unavailable (#{error.class}: #{error.message})"
end
