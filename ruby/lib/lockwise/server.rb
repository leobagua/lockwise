# frozen_string_literal: true

module Lockwise
  # What the lock has to know about the server.
  class Server
    SETTING = 'SELECT pg_settings.setting FROM pg_settings WHERE pg_settings.name = $1'

    def initialize(connection)
      @connection = connection
    end

    def deadlock_timeout
      @deadlock_timeout ||= setting('deadlock_timeout').to_f / 1000
    end

    # Postgres has it since version 17.
    def transaction_timeout?
      setting('server_version_num').to_i >= 170_000
    end

    private

    def setting(name)
      @connection.select(SETTING, [name]).first['setting']
    end
  end
end
