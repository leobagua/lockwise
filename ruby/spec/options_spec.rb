# frozen_string_literal: true

# With such a value the run would spin, never end or never try.
RSpec.describe Lockwise, 'with options that make no sense' do
  let(:connection) { connect }

  after { connection.close }

  it 'refuses an empty list of tables' do
    expect { described_class.with_lock(connection, []) { nil } }
      .to raise_error(ArgumentError, 'give at least one table')
  end

  { poll: 0, max_runtime: -5, max_attempts: 0, max_pause: -1, long_after: 0 }.each do |option, value|
    it "refuses #{option}: #{value}" do
      expect { described_class.with_lock(connection, 'accounts', option => value) { nil } }
        .to raise_error(ArgumentError, "#{option} has to be above zero")
    end
  end

  it 'refuses cooldown: -1' do
    expect { described_class.with_lock(connection, 'accounts', cooldown: -1) { nil } }
      .to raise_error(ArgumentError, 'cooldown has to be zero or more')
  end
end
