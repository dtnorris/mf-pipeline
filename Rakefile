# frozen_string_literal: true

desc "Run the in-memory unit tests (default)"
task(:unit) { require_relative "test/unit" }

desc "Run workbook, CLI and recovery integration tests"
task(:integration) { require_relative "test/integration" }

desc "Run every public test with line and branch coverage"
task(:test) { require_relative "test/all" }

namespace :test do
  desc "Run the full suite and write coverage/index.html"
  task coverage: :test

  desc "Show the slowest tests in the full suite"
  task :slow do
    require_relative "test/suite"
    TestSuite.run(:all, slow: true)
  end

  desc "Check Minitest structure without enforcing Ruby style"
  task :lint do
    sh RbConfig.ruby, "-S", "rubocop", "--config", ".rubocop-test.yml",
       "--cache", "false", "test", verbose: false
  end

  desc "Run each test file alone to expose load-order dependencies"
  task :deps do
    files = Dir["test/**/*_test.rb"].sort
    abort "No test files found" if files.empty?
    files.each do |file|
      puts "Checking #{file}"
      sh({ "TZ" => "UTC0" }, RbConfig.ruby, file, verbose: false)
    end
    puts "test:deps passed (#{files.size} independent files)"
  end

  desc "Enforce startup-inclusive budgets on the default and full commands"
  task :runtime do
    require_relative "test/budget"
    # Wait for Minitest's exit status before timing the next command.
    { unit: %w[-S rake unit], all: %w[test/all.rb] }.each do |suite, command|
      budget = TestBudget.new(suite)
      sh RbConfig.ruby, *command, verbose: false
      budget.check!("including startup")
    end
  end

  desc "Check runtime, coverage, Minitest structure and file independence"
  task contract: %i[runtime lint deps]
end

task default: :unit
