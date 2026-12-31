# frozen_string_literal: true

Sequel.migration do
  # A timed-out build must roll back with its migration checkpoint.
  transaction

  up do
    if supports_partial_indexes?
      add_index :llm_conversation_compactions, :replaces_message_to_id,
                name: :idx_llm_compactions_to_message, where: Sequel.~(replaces_message_to_id: nil)
    end
  end

  down do
    drop_index :llm_conversation_compactions, :replaces_message_to_id, name: :idx_llm_compactions_to_message if supports_partial_indexes?
  end
end
