# frozen_string_literal: true

RSpec.describe Lockwise, 'with another run on the same table' do
  let(:connection) { connect }

  before { create_accounts_table(connection) }
  after { connection.close }

  def turns_held(connection)
    connection.exec("SELECT count(*) FROM pg_locks WHERE pg_locks.locktype = 'advisory'").getvalue(0, 0).to_i
  end

  it 'gives up and names the other run when its turn does not come' do
    other = connect
    in_the_block = Queue.new
    first = Thread.new do
      described_class.with_lock(other, 'accounts') do
        in_the_block.push(true)
        sleep 1.5
      end
    end
    in_the_block.pop

    expect { described_class.with_lock(connection, 'accounts', max_runtime: 0.5) { nil } }
      .to raise_error(Lockwise::GaveUpError) { |error|
        expect(error.reason).to eq('another_run')
        expect(error.blockers.map(&:pid)).to eq([other.backend_pid])
      }
    first.join
    other.close
  end

  it 'gives its turn back when the run ends' do
    described_class.with_lock(connection, 'accounts') { nil }

    expect(turns_held(connection)).to eq(0)
  end

  it 'gives its turn back when the block fails' do
    expect { described_class.with_lock(connection, 'accounts') { raise 'the block failed' } }
      .to raise_error('the block failed')

    expect(turns_held(connection)).to eq(0)
  end
end
