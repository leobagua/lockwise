# frozen_string_literal: true

module Lockwise
  # Refuses the values that would make a run spin, never end or never try.
  module Options
    ABOVE_ZERO = %i[max_pause poll max_runtime max_table_age max_transaction_time max_attempts].freeze

    # long_after may be left out, and then the pause in use takes its place.
    def self.refuse_senseless(tables, options)
      raise ArgumentError, 'give at least one table' if Array(tables).empty?

      checked = options.slice(*ABOVE_ZERO)
      checked[:long_after] = options[:long_after] unless options[:long_after].nil?
      checked.each { |name, value| refuse(name, 'above zero') unless above_zero?(value) }
      refuse_negative_cooldown(options.fetch(:cooldown, 0))
    end

    def self.refuse_negative_cooldown(cooldown)
      refuse(:cooldown, 'zero or more') unless cooldown.is_a?(Numeric) && !cooldown.negative?
    end

    def self.above_zero?(value)
      value.is_a?(Numeric) && value.positive?
    end

    def self.refuse(name, expected)
      raise ArgumentError, "#{name} has to be #{expected}"
    end
    private_class_method :refuse_negative_cooldown, :above_zero?, :refuse
  end
end
