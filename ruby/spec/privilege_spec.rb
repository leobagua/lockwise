# frozen_string_literal: true

RSpec.describe Lockwise, 'with a role that cannot see the sessions of other roles' do
  let(:superuser) { connect_as_superuser }
  let(:connection) { connect(user: 'newcomer') }

  before do
    superuser.exec('DROP TABLE IF EXISTS notes')
    superuser.exec('DROP ROLE IF EXISTS newcomer')
    superuser.exec('CREATE ROLE newcomer LOGIN')
    superuser.exec('CREATE TABLE notes (id int)')
    superuser.exec('ALTER TABLE notes OWNER TO newcomer')
  end

  after do
    connection.close
    superuser.exec('DROP TABLE notes')
    superuser.exec('DROP ROLE newcomer')
    superuser.close
  end

  it 'refuses to run, because a table in use would look free' do
    block_ran = false

    expect { described_class.with_lock(connection, 'notes') { block_ran = true } }
      .to raise_error(Lockwise::MissingPrivilegeError, /newcomer cannot see .* pg_read_all_stats/)
    expect(block_ran).to be(false)
  end

  it 'runs once the role has pg_read_all_stats' do
    superuser.exec('GRANT pg_read_all_stats TO newcomer')

    described_class.with_lock(connection, 'notes') { connection.exec('ALTER TABLE notes ADD COLUMN note text') }

    expect(column_exists?(connection, 'note', table: 'notes')).to be(true)
  end
end
