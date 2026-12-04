# frozen_string_literal: true

module Lockwise
  # The moment by which something has to end.
  class Deadline
    def initialize(seconds, clock: Lockwise.method(:monotonic_now))
      @clock = clock
      @at = clock.call + seconds
    end

    def remaining = @at - @clock.call
    def passed? = remaining <= 0
    def within?(seconds) = remaining <= seconds
  end
end
