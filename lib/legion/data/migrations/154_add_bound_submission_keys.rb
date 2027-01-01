# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:tasks) do
      add_column :bound_submission_key, String, size: 64, null: true
      add_index :bound_submission_key, unique: true, name: :idx_tasks_bound_submission_key
    end

    alter_table(:tasks_archive) do
      add_column :bound_submission_key, String, size: 64, null: true
    end
  end
end
