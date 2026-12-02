# frozen_string_literal: true

RSpec.describe Lockwise, 'with functions of another role in the search path' do
  let(:superuser) { connect_as_superuser }
  let(:connection) { connect }

  before do
    create_accounts_table(connection)
    create_intruder_with_shadow_functions(superuser)
  end

  after do
    connection.close
    superuser.exec('DROP OWNED BY intruder')
    superuser.exec('DROP ROLE intruder')
    superuser.close
  end

  it 'calls the functions of Postgres, and none of the others' do
    described_class.with_lock(connection, 'accounts') { connection.exec('ALTER TABLE accounts ADD COLUMN note text') }

    expect(superuser.exec('SELECT DISTINCT function, ran_as FROM calls').to_a).to eq([])
    expect(column_exists?(connection, 'note')).to be(true)
  end
end
