# frozen_string_literal: true

# What the autovacuum is doing.
module Vacuums
  def wraparound_vacuum_waiting_on_archive?(connection)
    sql = <<~SQL
      SELECT count(*) FROM pg_stat_activity
       WHERE backend_type = 'autovacuum worker' AND wait_event_type = 'Lock'
         AND query LIKE 'autovacuum: VACUUM %archive (to prevent wraparound)'
    SQL
    connection.exec(sql).getvalue(0, 0) == '1'
  end
end
