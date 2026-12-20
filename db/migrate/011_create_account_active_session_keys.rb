Sequel.migration do
  change do
    create_table(:account_active_session_keys) do
      foreign_key :account_id, :accounts, type: :Bignum, null: false, on_delete: :cascade
      String :session_id, null: false
      DateTime :created_at, null: false, default: Sequel.lit('CURRENT_TIMESTAMP')
      DateTime :last_use, null: false, default: Sequel.lit('CURRENT_TIMESTAMP')
      primary_key %i[account_id session_id]
    end
  end
end
