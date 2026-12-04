# frozen_string_literal: true

require 'timeout'

# A timeout or a killed thread is no StandardError, so no rescue sees it.
RSpec.describe Lockwise, 'when the block is interrupted, on a pg connection' do
  let(:connection) { connect }
  let(:observer) { connect }

  before { create_accounts_table(connection) }
  after { [connection, observer].each(&:close) }

  def strong_lock_on_accounts?
    locks_in_mode(observer, 'AccessExclusiveLock').key?('accounts')
  end

  it 'ends the transaction when a timeout fires in the block' do
    expect do
      Timeout.timeout(0.5) do
        described_class.with_lock(connection, 'accounts') do
          connection.exec('ALTER TABLE accounts ADD COLUMN note text')
          sleep 5
        end
      end
    end.to raise_error(Timeout::Error)

    expect(connection.transaction_status).to eq(PG::PQTRANS_IDLE)
    expect(strong_lock_on_accounts?).to be(false)
  end

  it 'cancels the statement of the block that still runs, and ends the transaction' do
    started_at = monotonic_now

    expect do
      Timeout.timeout(0.5) do
        described_class.with_lock(connection, 'accounts') do
          connection.exec('ALTER TABLE accounts ADD COLUMN note text')
          connection.exec('SELECT pg_sleep(5)')
        end
      end
    end.to raise_error(Timeout::Error)

    expect(monotonic_now - started_at).to be < 3
    expect(connection.transaction_status).to eq(PG::PQTRANS_IDLE)
    expect(strong_lock_on_accounts?).to be(false)
  end

  it 'ends the transaction when the thread of the run is killed' do
    in_the_block = Queue.new
    run = Thread.new do
      described_class.with_lock(connection, 'accounts') do
        connection.exec('ALTER TABLE accounts ADD COLUMN note text')
        in_the_block.push(true)
        sleep 5
      end
    end
    in_the_block.pop
    run.kill
    run.join

    expect(connection.transaction_status).to eq(PG::PQTRANS_IDLE)
    expect(strong_lock_on_accounts?).to be(false)
  end
end
