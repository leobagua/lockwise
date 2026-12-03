# frozen_string_literal: true

module Storm
  # One DDL of the test: the statement, the tables it locks, and the lock that
  # lockwise takes first when Postgres would otherwise choose the order.
  Ddl = Struct.new(:name, :statement, :tables, :explicit_lock, keyword_init: true)

  # The DDLs, in an order that leaves the table as it was. Each one needs a
  # strong lock on the hot table, and each one works whatever the DDL before
  # it did, so that a strategy that gives up does not break the next one.
  module Ddls
    def self.all(table, key)
      child = 'lockwise_storm_child'
      [
        Ddl.new(name: 'add_column', tables: [table],
                statement: "ALTER TABLE #{table} ADD COLUMN IF NOT EXISTS lockwise_storm_flag integer"),
        Ddl.new(name: 'set_default', tables: [table],
                statement: "ALTER TABLE #{table} ADD COLUMN IF NOT EXISTS lockwise_storm_flag integer, " \
                           'ALTER COLUMN lockwise_storm_flag SET DEFAULT 0'),
        Ddl.new(name: 'add_check', tables: [table],
                statement: "ALTER TABLE #{table} DROP CONSTRAINT IF EXISTS lockwise_storm_check, " \
                           "ADD CONSTRAINT lockwise_storm_check CHECK (#{key} IS NOT NULL) NOT VALID"),
        Ddl.new(name: 'drop_check', tables: [table],
                statement: "ALTER TABLE #{table} DROP CONSTRAINT IF EXISTS lockwise_storm_check"),
        Ddl.new(name: 'create_trigger', tables: [table], explicit_lock: :share_row_exclusive_in_order,
                statement: "CREATE OR REPLACE TRIGGER lockwise_storm_trigger BEFORE UPDATE ON #{table} " \
                           'FOR EACH ROW WHEN (false) EXECUTE FUNCTION lockwise_storm_nothing()'),
        Ddl.new(name: 'drop_trigger', tables: [table],
                statement: "DROP TRIGGER IF EXISTS lockwise_storm_trigger ON #{table}"),
        Ddl.new(name: 'add_foreign_key', tables: [table, child], explicit_lock: :share_row_exclusive_in_order,
                statement: "ALTER TABLE #{child} DROP CONSTRAINT IF EXISTS lockwise_storm_foreign_key, " \
                           'ADD CONSTRAINT lockwise_storm_foreign_key ' \
                           "FOREIGN KEY (reference) REFERENCES #{table} (#{key}) NOT VALID"),
        Ddl.new(name: 'drop_foreign_key', tables: [table, child], explicit_lock: :access_exclusive_in_order,
                statement: "ALTER TABLE #{child} DROP CONSTRAINT IF EXISTS lockwise_storm_foreign_key"),
        Ddl.new(name: 'drop_column', tables: [table],
                statement: "ALTER TABLE #{table} DROP COLUMN IF EXISTS lockwise_storm_flag")
      ]
    end
  end
end
