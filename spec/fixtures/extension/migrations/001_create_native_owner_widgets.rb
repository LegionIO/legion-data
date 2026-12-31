# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:native_owner_widgets) do
      primary_key :id
      String :value, null: false
    end
  end
end
