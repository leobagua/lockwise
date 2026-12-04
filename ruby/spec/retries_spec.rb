# frozen_string_literal: true

# The sleep and the clock come from outside, so these examples do not wait.
RSpec.describe Lockwise::Retries do
  let(:now) { [0.0] }
  let!(:deadline) { Lockwise::Deadline.new(60, clock: -> { now.first }) }

  it 'rests for the cooldown' do
    slept = []

    described_class.new(6, 10.0, sleeper: ->(seconds) { slept << seconds }).rest

    expect(slept).to eq([10.0])
  end

  it 'goes on while there is room for another attempt' do
    retries = described_class.new(2, 10.0)

    retries.count_failure

    expect(retries.reason_to_stop('attempt_failed', deadline)).to be_nil
  end

  it 'stops when the attempts are exhausted' do
    retries = described_class.new(2, 10.0)

    2.times { retries.count_failure }

    expect(retries.reason_to_stop('attempt_failed', deadline)).to eq('attempts_exhausted')
  end

  it 'stops for the failure when the cooldown would end after the deadline' do
    retries = described_class.new(2, 10.0)

    retries.count_failure
    now[0] = 51.0

    expect(retries.reason_to_stop('attempt_failed', deadline)).to eq('attempt_failed')
  end
end
