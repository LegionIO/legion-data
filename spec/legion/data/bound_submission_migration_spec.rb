# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Bound submission identity migration' do
  it 'preserves old IDs, duplicate legacy keys and nullable unbound identity through upgrade and rollback' do
    original = Legion::Data.connection
    database = Sequel.sqlite(keep_reference: false)
    migrations = File.expand_path('../../../lib/legion/data/migrations', __dir__)
    Sequel::Migrator.run(database, migrations, target: 153)
    Legion::Data::Connection.sequel = database
    Legion::Data::Models.load
    task = Legion::Data::Model::Task
    first = task.create(status: 'task.completed', payload: ' { "old" : 1 } ', idempotency_key: 'reusable')
    second = task.create(status: 'task.queued', payload: '{"old":2}', idempotency_key: 'reusable')
    before = [first.refresh.values.dup, second.refresh.values.dup]

    Sequel::Migrator.run(database, migrations, target: 154)
    Legion::Data::Models.bind_model(model: task)
    expect(database.schema(:tasks_archive).map(&:first)).to include(:bound_submission_key)
    expect(task.order(:id).all.map { |row| row.values.slice(*before.first.keys) }).to eq(before)
    expect(task.where(bound_submission_key: nil).count).to eq(2)
    task.create(status: 'task.queued', bound_submission_key: 'actual-bound-key')
    expect { task.create(status: 'task.queued', bound_submission_key: 'actual-bound-key') }.to raise_error(Sequel::UniqueConstraintViolation)

    Sequel::Migrator.run(database, migrations, target: 153)
    Legion::Data::Models.bind_model(model: task)
    expect(task.columns).not_to include(:bound_submission_key)
    expect(database.schema(:tasks_archive).map(&:first)).not_to include(:bound_submission_key)
    expect(task.where(id: before.map { |row| row[:id] }).order(:id).all.map(&:values)).to eq(before)
    result = task.create_bound(values: {}, bound_submission_key: 'missing-feature', expected_graph: {})
    expect(result).to eq(success: false, created: false, reason: :unavailable)
  ensure
    Legion::Data::Connection.sequel = original
    Legion::Data::Models.load if original
    database&.disconnect
  end
end
