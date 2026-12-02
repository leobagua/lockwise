# frozen_string_literal: true

# Sessions of roles other than the owner of the tables.
module Roles
  # The superuser of the throwaway Postgres, for what the owner of the tables cannot do.
  def connect_as_superuser
    connect(user: 'postgres').tap { |superuser| superuser.exec('SET client_min_messages = warning') }
  end
end
