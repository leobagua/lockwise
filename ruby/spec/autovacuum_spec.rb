# frozen_string_literal: true

RSpec.describe Lockwise, 'with an autovacuum on the table' do
  let(:connection) { connect }

  before { create_ledger_table_with_a_slow_autovacuum(connection) }
  after { connection.close }

  it 'moves the autovacuum out of the way with the weak lock' do
    sleep 0.1 until autovacuum_running_on_ledger?(connection)
    sleep 0.5 # older than max_pause, and still not something to wait for
    cancellations_before = autovacuum_cancellations

    described_class.with_lock(connection, 'ledger', max_pause: 0.3, max_runtime: 10) do
      connection.exec('ALTER TABLE ledger ADD COLUMN note text')
    end

    expect(autovacuum_cancellations).to eq(cancellations_before + 1)
    expect(column_exists?(connection, 'note', table: 'ledger')).to be(true)
  end

  it 'does not find the next autovacuum waiting behind the weak lock' do
    sleep 0.1 until autovacuum_running_on_ledger?(connection)
    skips_before = autovacuum_skips
    most_waiting = 0

    described_class.with_lock(connection, 'ledger', max_pause: 0.3, max_runtime: 10) do
      give_up_at = monotonic_now + 5
      until autovacuum_skips > skips_before || monotonic_now > give_up_at
        most_waiting = [most_waiting, lock_requests_waiting_on_ledger(connection)].max
        sleep 0.05
      end
    end

    expect(autovacuum_skips).to be > skips_before # an autovacuum came back and found the weak lock
    expect(most_waiting).to eq(0)
  end
end
