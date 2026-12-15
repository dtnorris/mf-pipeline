# frozen_string_literal: true

desc "Run the in-memory unit tests (default)"
task(:unit) { require_relative "test/unit" }

desc "Run workbook, CLI and recovery integration tests"
task(:integration) { require_relative "test/integration" }

desc "Run every public test"
task(:test) { require_relative "test/all" }

task default: :unit
