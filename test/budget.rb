# frozen_string_literal: true

# Apply the same budgets inside the runner and around fresh commands.
class TestBudget
  # Start a monotonic timer for a named suite. Thresholds are in milliseconds.
  def initialize(suite)
    @started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @suite = suite
    @warning, @limit = suite == :unit ? [200, 250] : [1_250, 1_500]
  end

  # Print the measurement and stop with a nonzero status on an overrun.
  def check!(scope)
    elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started) * 1000
    puts format("%s runtime (%s) %.1f ms (warn %d ms, limit %d ms)",
                @suite, scope, elapsed, @warning, @limit)
    $stdout.flush
    abort "FAILED: #{@suite} runtime exceeded #{@limit} ms" if elapsed > @limit
    warn "Runtime warning. Run rake test:slow to investigate." if elapsed >= @warning
  end
end
