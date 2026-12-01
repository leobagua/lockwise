# frozen_string_literal: true

module Lockwise
  # How many times the lock starts over, and how long it rests in between.
  # Each attempt makes a regular autovacuum yield again, so they have a ceiling.
  class Retries
    def initialize(max_attempts, cooldown)
      @max_attempts = max_attempts
      @cooldown = cooldown
      @attempts = 0
    end

    # Counts the attempt that has just failed. Gives the reason to stop, or
    # nothing when there is room for another attempt.
    def reason_to_stop_after(failure, deadline)
      @attempts += 1
      return 'attempts_exhausted' if @attempts >= @max_attempts

      failure if Lockwise.monotonic_now + @cooldown >= deadline
    end

    def rest
      sleep(@cooldown)
    end
  end
end
