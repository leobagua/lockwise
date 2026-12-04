# frozen_string_literal: true

# The default max_pause is 3 seconds, chosen for a server with a
# deadlock_timeout of 5 seconds. The server of the specs has 1 second.
RSpec.describe Lockwise, 'with the default max_pause' do
  let(:connection) { connect }
  let(:superuser) { connect(user: 'postgres') }

  before { create_accounts_table(connection) }

  after do
    superuser.exec('ALTER SYSTEM RESET deadlock_timeout')
    superuser.exec('SELECT pg_reload_conf()')
    [connection, superuser].each(&:close)
  end

  def lock_timeout_of_the_ddl
    described_class.with_lock(connection, 'accounts') do
      connection.exec('SHOW lock_timeout').getvalue(0, 0)
    end
  end

  # A session reads the new value of the server before its next statement.
  def change_deadlock_timeout_to(value)
    superuser.exec("ALTER SYSTEM SET deadlock_timeout = '#{value}'")
    superuser.exec('SELECT pg_reload_conf()')
    sleep 0.1 until connection.exec('SHOW deadlock_timeout').getvalue(0, 0) == value
  end

  it 'pauses for 900 ms at most on a server with a deadlock_timeout of 1 second' do
    change_deadlock_timeout_to('1s')

    expect(lock_timeout_of_the_ddl).to eq('900ms')
  end

  it 'pauses for 3 seconds at most on a server with a deadlock_timeout of 5 seconds' do
    change_deadlock_timeout_to('5s')

    expect(lock_timeout_of_the_ddl).to eq('3s')
  end
end
