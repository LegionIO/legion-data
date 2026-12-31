# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Ledger retention indexes' do
  let(:migration_path) { File.expand_path('../../../lib/legion/data/migrations', __dir__) }
  let(:conversations) { Legion::Data::Models::LLM::Conversation }
  let(:messages) { Legion::Data::Models::LLM::Message }
  let(:requests) { Legion::Data::Models::LLM::MessageInferenceRequest }
  let(:compactions) { Legion::Data::Models::LLM::ConversationCompaction }
  let(:indexes) do
    {
      idx_llm_requests_parent_request:  :parent_request_id,
      idx_llm_compactions_from_message: :replaces_message_from_id,
      idx_llm_compactions_to_message:   :replaces_message_to_id
    }
  end

  # The SQLite adapter omits partial indexes from Database#indexes.
  def partial_columns(database:, table:, **)
    if database.database_type == :postgres
      full = database.indexes(table).keys
      return database.indexes(table, include_partial: true).except(*full).transform_values { |index| index.fetch(:columns).first }
    end

    rows = database.fetch(<<~SQL, table.to_s)
      SELECT indexes.name AS index_name, columns.name AS column_name
      FROM pragma_index_list(?) AS indexes
      JOIN pragma_index_info(indexes.name) AS columns ON columns.seqno = 0
      WHERE indexes.partial = 1
    SQL
    rows.all.to_h { |row| [row.fetch(:index_name).to_sym, row.fetch(:column_name).to_sym] }
  end

  def retention_indexes(database:, **)
    parent = partial_columns(database: database, table: requests.table_name)
    boundaries = partial_columns(database: database, table: compactions.table_name)
    parent.merge(boundaries).slice(*indexes.keys)
  end

  it 'indexes each nullable reference as a leading column on the configured database' do
    expect(retention_indexes(database: Legion::Data.connection)).to eq(indexes)
  end

  it 'preserves existing references through each migration, reversal and reapplication' do
    database = Sequel.sqlite
    Sequel::Migrator.run(database, migration_path, target: 150)
    bindings = [conversations, messages, requests, compactions].to_h { |model| [model, model.dataset] }
    bindings.each_key { |model| model.set_dataset(database.from(model.table_name)) }

    old = conversations.create
    kept = conversations.create
    first = messages.create(conversation_id: old.id, role: 'user', seq: 1)
    last = messages.create(conversation_id: old.id, role: 'assistant', seq: 2)
    parent = requests.create(conversation_id: old.id)
    child = requests.create(conversation_id: kept.id, parent_request_id: parent.id)
    summary = compactions.create(conversation_id: kept.id, replaces_message_from_id: first.id, replaces_message_to_id: last.id)

    snapshots = bindings.keys.to_h { |model| [model, model.order(:id).naked.all] }
    [151, 152, 153, 152, 151, 150, 153].each do |version|
      Sequel::Migrator.run(database, migration_path, target: version)
      expect(retention_indexes(database: database)).to eq(indexes.first(version - 150).to_h)
      snapshots.each { |model, rows| expect(model.order(:id).naked.all).to eq(rows) }
    end

    conversations.where(id: old.id).delete
    expect(child.refresh.parent_request_id).to be_nil
    expect(summary.refresh.values).to include(replaces_message_from_id: nil, replaces_message_to_id: nil)
    expect(conversations.count).to eq(1)
  ensure
    bindings&.each { |model, dataset| model.set_dataset(dataset) }
    database&.disconnect
  end
end
