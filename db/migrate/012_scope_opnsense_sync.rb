Sequel.migration do
  change do
    alter_table(:counters) { add_column :opnsense_target, String }
    alter_table(:port_transitions) { add_column :opnsense_target, String }
  end
end
