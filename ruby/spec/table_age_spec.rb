# frozen_string_literal: true

RSpec.describe Lockwise, 'with a table that needs a freeze' do
  let(:connection) { connect }

  after { connection.close }

  def refused_table(name)
    block_ran = false
    described_class.with_lock(connection, name, max_table_age: 500) { block_ran = true }
  rescue Lockwise::TableMaxAgeReachedError => e
    [e.table, block_ran]
  end

  it 'refuses a table that is older than max_table_age' do
    create_accounts_table(connection)
    use_transaction_ids(connection, 1000)

    expect(refused_table('accounts')).to eq(['accounts', false])
  end

  it 'refuses a partitioned table with an old partition' do
    create_events_table_with_two_partitions(connection)
    use_transaction_ids(connection, 1000)
    freeze(connection, 'events_1')

    expect(refused_table('events')).to eq(['events_2', false])
  end

  it 'refuses a table when a table that inherits from it is old' do
    create_vehicles_table_with_a_table_that_inherits_from_it(connection)
    use_transaction_ids(connection, 1000)
    # Up to Postgres 17 a VACUUM of the parent leaves the tables that inherit from it alone.
    freeze(connection, connection.server_version < 180_000 ? 'vehicles' : 'ONLY vehicles')

    expect(refused_table('vehicles')).to eq(['trucks', false])
  end

  it 'refuses a table with an old TOAST table' do
    create_accounts_table(connection)
    connection.exec('ALTER TABLE accounts ADD COLUMN note text')
    use_transaction_ids(connection, 1000)
    freeze(connection, 'accounts', 'FREEZE, PROCESS_TOAST false')

    expect(refused_table('accounts').first).to start_with('pg_toast.')
  end

  it 'runs on a table that is younger than max_table_age' do
    create_accounts_table(connection)

    expect(refused_table('accounts')).to be(true)
  end
end
