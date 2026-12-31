# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Data::Models, 'shared database replacement' do
  let(:task) { Legion::Data::Model::Task }
  let(:node) { Legion::Data::Model::Node }
  let(:conversation) { Legion::Data::Models::LLM::Conversation }
  let(:message) { Legion::Data::Models::LLM::Message }

  def connect(database:)
    Legion::Data::Connection.sequel = database
    described_class.load
  end

  def record(marker:)
    parent = task.create(status: 'task.completed')
    task.create(parent_id: parent.id, status: 'task.completed', payload: marker)
    thread = conversation.create
    message.create(conversation_id: thread.id, role: marker, seq: 1)
    [parent.id, thread.id]
  end

  def expect_graph(ids:, marker:, database:)
    parent = task[ids.first]
    thread = conversation[ids.last]
    expect(Sequel::Model.db).to equal(database)
    expect(parent.children_dataset.db).to equal(database)
    expect(parent.children.map(&:payload)).to eq([marker])
    expect(thread.messages_dataset.db).to equal(database)
    expect(thread.messages.map(&:role)).to eq([marker])
  end

  it 'rebinds existing named models and previously traversed associations without moving independent datasets' do
    original = Legion::Data.connection
    original_nodes = node.dataset
    first = Sequel.sqlite(keep_reference: false)
    second = Sequel.sqlite(keep_reference: false)
    incomplete = Sequel.sqlite(keep_reference: false)
    migrations = File.expand_path('../../../lib/legion/data/migrations', __dir__)
    [first, second].each { |database| Sequel::Migrator.run(database, migrations) }

    connect(database: first)
    node.set_dataset(original_nodes)
    ids = record(marker: 'user')
    expect_graph(ids: ids, marker: 'user', database: first)

    expect { connect(database: incomplete) }.to raise_error(Sequel::DatabaseError)
    expect(Legion::Settings[:data][:models][:loaded]).to be(false)
    connect(database: second)
    expect(task.count).to eq(0)
    expect(record(marker: 'assistant')).to eq(ids)
    expect_graph(ids: ids, marker: 'assistant', database: second)
    expect(node.db).to equal(original)

    connect(database: first)
    expect_graph(ids: ids, marker: 'user', database: first)
  ensure
    connect(database: original) if original
    node.set_dataset(original_nodes) if original_nodes
    first&.disconnect
    second&.disconnect
    incomplete&.disconnect
  end
end
