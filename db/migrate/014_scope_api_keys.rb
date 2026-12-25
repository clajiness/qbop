Sequel.migration do
  transaction

  up do
    alter_table(:api_keys) do
      add_column :scope, String, null: false, default: 'read'
      add_constraint(:api_keys_scope, scope: %w[read wireguard both])
    end
    self[:api_keys].update(scope: 'both')
  end

  down do
    alter_table(:api_keys) do
      drop_constraint :api_keys_scope
      drop_column :scope
    end
  end
end
