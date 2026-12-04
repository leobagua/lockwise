# frozen_string_literal: true

module Lockwise
  # What the lock has to know about the server.
  class Server
    SETTING = 'SELECT pg_settings.setting FROM pg_catalog.pg_settings WHERE pg_settings.name = $1'

    # Gives the role back when it lacks the privileges of pg_read_all_stats.
    ROLE_THAT_SEES_NO_SESSION = <<~SQL
      SELECT current_user AS role WHERE NOT pg_catalog.pg_has_role(current_user, 'pg_read_all_stats', 'USAGE')
    SQL

    PAUSE_PERCENTAGE_OF_DEADLOCK_TIMEOUT = 90

    def initialize(connection)
      @connection = connection
    end

    def deadlock_timeout
      @deadlock_timeout ||= setting('deadlock_timeout').to_f / 1000
    end

    # The DDL gives up its wait before Postgres looks for a deadlock, so no
    # session is ended by one.
    def pause_in_use(max_pause)
      [max_pause, deadlock_timeout * PAUSE_PERCENTAGE_OF_DEADLOCK_TIMEOUT / 100.0].min
    end

    # Postgres has it since version 17.
    def transaction_timeout?
      return @transaction_timeout if defined?(@transaction_timeout)

      @transaction_timeout = setting('server_version_num').to_i >= 170_000
    end

    # To such a role the sessions of other roles show no transaction and no
    # query, so a table in use would look free.
    def refuse_role_that_sees_no_session
      blind = @connection.select(ROLE_THAT_SEES_NO_SESSION, []).first
      raise MissingPrivilegeError, blind['role'] if blind
    end

    private

    def setting(name)
      @connection.select(SETTING, [name]).first['setting']
    end
  end
end
