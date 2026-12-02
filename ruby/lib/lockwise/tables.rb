# frozen_string_literal: true

module Lockwise
  # The tables of one run. Postgres reads each name as SQL does and gives back
  # the form to use in a statement, already quoted, with the schema when it is
  # needed.
  class Tables
    RESOLVE = <<~SQL
      SELECT given.name::regclass::text AS statement_name, given.name::regclass::oid AS oid
        FROM pg_catalog.unnest($1::text[]) WITH ORDINALITY AS given(name, position)
       ORDER BY given.position
    SQL

    # The oldest of the tables, their partitions, the tables that inherit from
    # them and their TOAST tables, by transaction age or by multixact age. A
    # partitioned table and a foreign table hold no rows, so they have no age.
    OLDEST = <<~SQL.freeze
      WITH RECURSIVE #{Queries::FAMILY},
      relations AS (
        SELECT family.oid FROM family
        UNION
        SELECT pg_class.reltoastrelid FROM pg_catalog.pg_class JOIN family ON family.oid = pg_class.oid
      )
      SELECT pg_class.oid::regclass::text AS name,
             pg_catalog.age(pg_class.relfrozenxid) AS age,
             pg_catalog.mxid_age(pg_class.relminmxid) AS multixact_age
        FROM pg_catalog.pg_class
        JOIN relations ON relations.oid = pg_class.oid
       WHERE pg_class.relkind IN ('r', 't', 'm')
       ORDER BY greatest(pg_catalog.age(pg_class.relfrozenxid), pg_catalog.mxid_age(pg_class.relminmxid)) DESC
       LIMIT 1
    SQL

    # The two ages of a table, and the column of OLDEST that holds each one.
    AGE_COLUMN_BY_UNIT = { 'transactions' => 'age', 'multixacts' => 'multixact_age' }.freeze

    attr_reader :names

    def initialize(connection, names, max_age)
      @connection = connection
      @names = Array(names).map(&:to_s)
      @max_age = max_age
    end

    # A table this old needs its vacuum to freeze rows, and every attempt
    # here would make that vacuum yield. Old multixacts call for the same
    # vacuum as old transactions.
    def refuse_too_old
      oldest = @connection.select(OLDEST, [@names]).first
      return unless oldest

      AGE_COLUMN_BY_UNIT.each do |unit, column|
        age = oldest[column].to_i
        raise TableMaxAgeReachedError.new(oldest['name'], age, @max_age, unit) if age > @max_age
      end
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
