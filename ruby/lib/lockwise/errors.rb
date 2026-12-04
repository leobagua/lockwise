# frozen_string_literal: true

module Lockwise
  class Error < StandardError; end
  class TransactionOpenError < Error; end

  # Raised before any lock is asked for, when the role cannot see what the
  # sessions of other roles are doing.
  class MissingPrivilegeError < Error
    def initialize(role)
      super("#{role} cannot see the sessions of other roles, grant it pg_read_all_stats")
    end
  end

  # Raised before any lock is asked for, when a table needs a freeze first.
  class TableMaxAgeReachedError < Error
    attr_reader :table, :age

    def initialize(table, age, max_table_age, unit = 'transactions')
      @table = table
      @age = age
      super("#{table} is #{age} #{unit} old, above max_table_age (#{max_table_age})")
    end
  end

  # started tells one transaction of a session from the next. A regular
  # autovacuum yields to the weak lock, so nobody has to wait for it. One that
  # prevents wraparound does not yield.
  Blocker = Struct.new(:pid, :application, :backend_type, :age, :started, :yields_to_weak_lock, :waiting,
                       :prevents_wraparound, keyword_init: true) do
    def autovacuum? = backend_type == 'autovacuum worker'
  end

  # Raised when the time runs out before the strong lock could be asked for.
  class GaveUpError < Error
    # The reasons that follow a lock request of the DDL.
    WAITS_OF_THE_DDL = [Reason::ATTEMPT_FAILED, Reason::ATTEMPTS_EXHAUSTED, Reason::DEADLOCK].freeze

    attr_reader :reason, :blockers

    def initialize(reason, blockers)
      @reason = reason
      @blockers = blockers
      super("gave up (#{reason}), blocked by #{describe_blockers}")
    end

    private

    def describe_blockers
      return nobody if blockers.empty?

      blockers.map { |blocker| "#{name_of(blocker)} (#{blocker.backend_type}, #{blocker.age.round(1)}s)" }.join(', ')
    end

    # The DDL can wait for a table that is not in the list, such as the other
    # table of a foreign key, and nobody looks at the sessions on that table.
    def nobody
      return 'no session in sight' unless WAITS_OF_THE_DDL.include?(reason)

      'no session on the tables of the list, so the DDL may have waited for a table outside the list'
    end

    # A prepared transaction has no pid. Its application is its identifier.
    def name_of(blocker)
      blocker.pid ? "pid #{blocker.pid}" : blocker.application
    end
  end
end
