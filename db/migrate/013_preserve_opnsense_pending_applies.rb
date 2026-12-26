Sequel.migration do
  change do
    alter_table(:counters) { add_column :opnsense_inactive_pending_applies, String, text: true }
  end
end
