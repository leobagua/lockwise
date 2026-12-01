# frozen_string_literal: true

module Lockwise
  # The tables of one run. Postgres reads each name as SQL does and gives back
  # the form to use in a statement, already quoted, with the schema when it is
  # needed.
  class Tables
    RESOLVE = <<~SQL
      SELECT given.name::regclass::text AS statement_name, given.name::regclass::oid AS oid
        FROM unnest($1::text[]) WITH ORDINALITY AS given(name, position)
       ORDER BY given.position
    SQL

    # The oldest of the tables, their partitions and their TOAST tables. A
    # partitioned table holds no rows, so it has no age.
    OLDEST = <<~SQL
      WITH tables AS (
        SELECT target::oid AS oid FROM unnest($1::regclass[]) AS target
        UNION
        SELECT pg_partition_tree.relid::oid FROM unnest($1::regclass[]) AS target, pg_partition_tree(target)
      ),
      relations AS (
        SELECT tables.oid FROM tables
        UNION
        SELECT pg_class.reltoastrelid FROM pg_class JOIN tables ON tables.oid = pg_class.oid
      )
      SELECT pg_class.oid::regclass::text AS name, age(pg_class.relfrozenxid) AS age
        FROM pg_class
        JOIN relations ON relations.oid = pg_class.oid
       WHERE pg_class.relkind <> 'p'
       ORDER BY age(pg_class.relfrozenxid) DESC
       LIMIT 1
    SQL

    attr_reader :names

    def initialize(connection, names, max_age)
      @connection = connection
      @names = Array(names).map(&:to_s)
      @max_age = max_age
    end

    # A table this old needs its vacuum to freeze rows, and every attempt
    # here would make that vacuum yield.
    def refuse_too_old
      oldest = @connection.select(OLDEST, [@names]).first
      return unless oldest && oldest['age'].to_i > @max_age

      raise TableMaxAgeReachedError.new(oldest['name'], oldest['age'].to_i, @max_age)
    end

    def in_list_order
      resolved.map { |row| row['statement_name'] }
    end

    # Two runs that share tables take the weak locks in the same order, so
    # that they queue instead of deadlocking.
    def in_a_stable_order
      resolved.sort_by { |row| row['oid'].to_i }.map { |row| row['statement_name'] }
    end

    def oids_in_a_stable_order
      resolved.map { |row| row['oid'].to_i }.sort
    end

    private

    def resolved
      @resolved ||= @connection.select(RESOLVE, [@names])
    end
  end
end
