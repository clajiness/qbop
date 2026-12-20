require 'sequel'
require 'tmpdir'
require_relative '../../framework/active_sessions'

RSpec.describe Framework::ActiveSessions do # rubocop:disable Metrics/BlockLength
  let(:policy) { described_class.new({}) }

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

  it 'uses validated idle and absolute configuration' do
    expect(policy.idle_seconds).to eq(1800)
    expect(policy.lifetime_seconds).to eq(43_200)
    expect(described_class.new('WEB_SESSION_IDLE_SECONDS' => '120').idle_seconds).to eq(120)
    expect { described_class.new('WEB_SESSION_IDLE_SECONDS' => '0') }.to raise_error(ArgumentError, /IDLE_SECONDS/)
    expect { described_class.new('WEB_SESSION_MAX_AGE_SECONDS' => 'garbage') }.to raise_error(ArgumentError, /MAX_AGE/)
    expect { described_class.new('WEB_SESSION_MAX_AGE_SECONDS' => '60') }
      .to raise_error(ArgumentError, /must not exceed/)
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
