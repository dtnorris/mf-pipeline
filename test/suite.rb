# frozen_string_literal: true

require "minitest/autorun"
require_relative "budget"

# Run one public suite in this process, with the ordinary Minitest dots.
class TestSuite < Minitest::Reporter
  # Committed full-suite floors. Raise deliberately after adding coverage.
  FLOORS = { line: [808, 856], branch: [294, 409] }.freeze

  # Capture before requiring application code. Empty suites are a setup error.
  def self.run(suite, slow: false)
    abort "Select one suite per process" if @runner
    @runner = new(suite, slow)
    Minitest.register_plugin(self)
    # Avoid repeated local time zone lookups in Rubyzip on macOS.
    ENV["TZ"] = "UTC0" unless suite == :unit
    groups = suite == :all ? %i[unit integration] : [suite]
    selected = groups.flat_map do |group|
      files = Dir[File.join(__dir__, group.to_s, "**", "*_test.rb")].sort
      abort "No #{group} tests found" if files.empty?
      files
    end
    if suite == :all
      misplaced = Dir[File.join(__dir__, "**", "*_test.rb")] - selected
      abort "Place tests under test/unit or test/integration: #{misplaced.join(', ')}" if misplaced.any?
    end
    selected.each { |path| require path }
  end

  # Register alongside the standard reporters. Keep selection flags available
  # so a focused run never overwrites the whole-suite report.
  def self.minitest_plugin_init(options)
    @runner.options = options
    Minitest.reporter << @runner
  end

  # Start the monotonic clock and fresh production-only instrumentation.
  def initialize(suite, slow)
    super()
    @budget = TestBudget.new(suite)
    @suite = suite
    @times = [] if slow
    @runs = 0
    @skips = 0
    @passed = true
    return if suite == :integration

    gem "simplecov", "~> 0.22.0"
    require "simplecov"
    # Minitest calls report after the final test. Earlier exit hooks see only loads.
    SimpleCov.external_at_exit = true
    SimpleCov.start do
      root File.expand_path("..", __dir__)
      command_name "mf-pipeline #{suite}"
      enable_coverage :branch
      use_merging false
      add_filter { |file| !file.filename.start_with?(File.join(SimpleCov.root, "lib/")) }
      track_files File.join(root, "lib/**/*.rb") if suite == :all
    end
  end

  # Record skips and optionally collect individual timings from Minitest.
  def record(result)
    @runs += 1
    @skips += 1 if result.skipped?
    @times << [result.time, "#{result.klass}##{result.name}"] if @times
  end

  # Report elapsed wall time and gate the suite independently of test results.
  def report
    abort "No #{@suite} tests ran" if @runs.zero?
    fail_check "Skipped tests are not allowed" if @skips.positive?
    @times&.max(5)&.each do |seconds, name|
      puts format("%8.2f ms  %s", seconds * 1000, name)
    end
    check_coverage unless @suite == :integration
    @budget.check!("in process")
  end

  # Return the additional health verdict to Minitest's composite reporter.
  def passed?
    @passed
  end

  private

  # Do not merge previous runs or give a filtered subset a full-suite verdict.
  # Compare exact ratios so a rounded percentage cannot hide a decrease.
  def check_coverage
    result = SimpleCov.result
    if options[:filter] || options[:include] || options[:exclude]
      puts "Filtered run. No coverage verdict or report."
      return
    end
    if @suite == :unit
      puts "Unit coverage (loaded library files only)"
      result.coverage_statistics.each do |kind, stats|
        puts format("%s %.2f%% (%d/%d)", kind, stats.percent, stats.covered, stats.total)
      end
      return
    end

    result.format!
    FLOORS.each do |kind, (hits, total)|
      actual = result.coverage_statistics.fetch(kind)
      next if actual.total.positive? && actual.covered * total >= hits * actual.total

      fail_check "#{kind} coverage #{actual.covered}/#{actual.total} below #{hits}/#{total}"
    end
  end

  # Preserve the normal failure diagnostics and return a failing process status.
  def fail_check(message)
    $stdout.flush
    warn "FAILED: #{message}"
    @passed = false
  end
end
