# frozen_string_literal: true

Sequel.migration do
  # A timed-out build must roll back with its migration checkpoint.
  transaction

  up do
    if supports_partial_indexes?
      add_index :llm_message_inference_requests, :parent_request_id,
                name: :idx_llm_requests_parent_request, where: Sequel.~(parent_request_id: nil)
    end
  end

  down do
    drop_index :llm_message_inference_requests, :parent_request_id, name: :idx_llm_requests_parent_request if supports_partial_indexes?
  end
end
