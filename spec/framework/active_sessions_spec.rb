require 'sequel'
require 'tmpdir'
require_relative '../../framework/active_sessions'

RSpec.describe Framework::ActiveSessions do # rubocop:disable Metrics/BlockLength
  let(:policy) { described_class.new(1800, 43_200) }

  def create_table(db)
    db.create_table(described_class::TABLE) do
      Integer :account_id, null: false
      String :session_id, null: false
      DateTime :last_use, default: Sequel.lit('CURRENT_TIMESTAMP'), null: false
      DateTime :created_at, default: Sequel.lit('CURRENT_TIMESTAMP'), null: false
      primary_key %i[account_id session_id]
    end
  end

  def seconds_ago(seconds)
    Sequel.function(:datetime, described_class::NOW, "-#{seconds} seconds")
  end

  {
    [0, 60] => :created_at,
    [120, 0] => :last_use,
    [0, 0] => nil
  }.each do |(idle, lifetime), expiration_column|
    it "checks and prunes only enabled limits with idle #{idle} and maximum age #{lifetime}" do
      policy = described_class.new(idle, lifetime)
      db = Sequel.sqlite
      create_table(db)
      rows = db[described_class::TABLE].where(account_id: 1)
      timestamps = { last_use: seconds_ago(120), created_at: seconds_ago(120) }
      rows.insert(account_id: 1, session_id: 'active', **timestamps.except(expiration_column))
      rows.insert(account_id: 1, session_id: 'aged', **timestamps)
      active = rows.where(session_id: 'active')
      aged = rows.where(session_id: 'aged')

      expect(policy.active?(active)).to be(true)
      expect(policy.active?(active, touch: true)).to be(true)
      expect(policy.active?(aged)).to eq(expiration_column.nil?)
      expect(policy.active?(aged, touch: true)).to eq(expiration_column.nil?)
      expect(policy.prune(rows)).to eq(expiration_column ? 1 : 0)
      expect(active.count).to eq(1)
      active.delete
      expect(policy.active?(active)).to be(false)
      expect(policy.active?(active, touch: true)).to be(false)
    ensure
      db&.disconnect
    end
  end

  %i[last_use created_at].zip([1800, 43_200]).each do |column, deadline|
    it "does not renew a row at the #{column} deadline" do
      db = Sequel.sqlite
      create_table(db)
      row = db[described_class::TABLE].where(account_id: 1, session_id: 'synthetic')
      row.insert(account_id: 1, session_id: 'synthetic')
      expect(policy.active?(row, touch: true)).to be(true)
      row.update(column => seconds_ago(deadline))
      expect(policy.active?(row)).to be(false)
      expect(policy.active?(row, touch: true)).to be(false)
      expect(row.count).to eq(1)
    ensure
      db&.disconnect
    end
  end

  it 'only prunes a bounded number of expired rows from the issuing account' do
    db = Sequel.sqlite
    create_table(db)
    rows = db[described_class::TABLE]
    count = described_class::CLEANUP_BATCH + 1
    count.times { |n| rows.insert(account_id: 1, session_id: n.to_s, last_use: seconds_ago(1800)) }
    rows.insert(account_id: 1, session_id: 'current')
    rows.insert(account_id: 2, session_id: 'another', last_use: seconds_ago(1800))

    expect(policy.prune(rows.where(account_id: 1))).to eq(described_class::CLEANUP_BATCH)
    expect(rows.count).to eq(3)
    expect(policy.active?(rows.where(account_id: 1, session_id: 'current'))).to be(true)
  ensure
    db&.disconnect
  end

  it 'keeps passive checks read-only during a concurrent write and cannot touch a revoked row' do
    Dir.mktmpdir do |dir|
      file = File.join(dir, 'sessions.sqlite3')
      writer = Sequel.sqlite(file, timeout: 20)
      reader = Sequel.sqlite(file, timeout: 20)
      create_table(writer)
      writer[described_class::TABLE].insert(account_id: 1, session_id: 'synthetic')
      row = reader[described_class::TABLE].where(account_id: 1, session_id: 'synthetic')
      writer.transaction do
        writer[described_class::TABLE].delete
        expect(policy.active?(row)).to be(true)
        expect { policy.active?(row, touch: true) }.to raise_error(Sequel::DatabaseError)
      end
      expect(policy.active?(row)).to be(false)
      expect(policy.active?(row, touch: true)).to be(false)
      expect(row).to be_empty
    ensure
      reader&.disconnect
      writer&.disconnect
    end
  end
end
