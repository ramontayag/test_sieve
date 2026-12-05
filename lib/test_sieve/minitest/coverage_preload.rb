# frozen_string_literal: true

# Preload via RUBYOPT before Rails or application code loads so Ruby's Coverage
# instruments eager-loaded files with :lines mode (required by CoverageCollector).
begin
  require "coverage"
  ::Coverage.start(lines: true, eval: true) unless ::Coverage.running?
rescue LoadError, StandardError => error
  warn "TestSieve: coverage preload unavailable (#{error.class}: #{error.message})"
end
