# frozen_string_literal: true

module Lockwise
  OPTIONS_ABOVE_ZERO = %i[max_pause poll max_runtime max_table_age max_transaction_time max_attempts].freeze
  private_constant :OPTIONS_ABOVE_ZERO

  # What the caller asked for. The defaults are the ones of the README. A
  # value that would make a run spin, never end or never try is refused.
  Options = Struct.new(:access_exclusive_in_order, :share_row_exclusive_in_order, :max_pause, :poll, :cooldown,
                       :max_runtime, :max_table_age, :max_transaction_time, :max_attempts, :long_after,
                       keyword_init: true) do
    def initialize(access_exclusive_in_order: false, share_row_exclusive_in_order: false, max_pause: 3.0, poll: 0.2,
                   cooldown: 10.0, max_runtime: 120.0, max_table_age: 1_000_000_000, max_transaction_time: 60.0,
                   max_attempts: 6, long_after: nil)
      super
      refuse_both_explicit_locks
      refuse_senseless_values
    end

    # The lock to take on the tables before the block runs, when one was asked for.
    def explicit_lock
      return 'ACCESS EXCLUSIVE' if access_exclusive_in_order

      'SHARE ROW EXCLUSIVE' if share_row_exclusive_in_order
    end

    private

    def refuse_both_explicit_locks
      return unless access_exclusive_in_order && share_row_exclusive_in_order

      raise ArgumentError, 'choose access_exclusive_in_order or share_row_exclusive_in_order, not both'
    end

    # long_after may be left out, and then the pause in use takes its place.
    def refuse_senseless_values
      OPTIONS_ABOVE_ZERO.each { |name| refuse(name, 'above zero') unless above_zero?(self[name]) }
      refuse(:long_after, 'above zero') unless long_after.nil? || above_zero?(long_after)
      refuse(:cooldown, 'zero or more') unless cooldown.is_a?(Numeric) && !cooldown.negative?
    end

    def above_zero?(value)
      value.is_a?(Numeric) && value.positive?
    end

    def refuse(name, expected)
      raise ArgumentError, "#{name} has to be #{expected}"
    end
  end
end
