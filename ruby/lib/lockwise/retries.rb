# frozen_string_literal: true

module Lockwise
  # How many times the lock starts over, and how long it rests in between.
  # Each attempt makes a regular autovacuum yield again, so they have a ceiling.
  class Retries
    def initialize(max_attempts, cooldown, sleeper: Kernel.method(:sleep))
      @max_attempts = max_attempts
      @cooldown = cooldown
      @sleeper = sleeper
      @attempts = 0
    end

    def count_failure
      @attempts += 1
    end

    # The reason to stop, or nothing when there is room for another attempt.
    def reason_to_stop(failure, deadline)
      return Reason::ATTEMPTS_EXHAUSTED if @attempts >= @max_attempts

      failure if deadline.within?(@cooldown)
    end

    def rest
      @sleeper.call(@cooldown)
    end
  end
end
