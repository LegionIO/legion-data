# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Data::Model::Task, 'historical Tasker backup restore' do
  around do |example|
    original = Legion::Data.connection
    @database = Sequel.sqlite(keep_reference: false)
    Sequel::Migrator.run(@database, File.expand_path('../../../lib/legion/data/migrations', __dir__))
    connect(database: @database)
    example.run
  ensure
    connect(database: original) if original
    @database&.disconnect
  end

  def connect(database:)
    Legion::Data::Connection.sequel = database
    Legion::Data::Models.load
  end

  def create_tasker_schema(database: @database)
    # The schema is exactly the table from Tasker's immutable migration 001.
    database.create_table(:tasker_delayed_dispatch_backups) do
      Integer :task_id, primary_key: true
      String :original_values, text: true, null: false
      String :canonical_values, text: true, null: false
    end
    expect(described_class.restore_delayed_dispatch_backups!).to eq(restored: 0)
  end

  def seed_backup(marker: 'original')
    task = described_class.create(status: 'task.delayed', payload: '{"canonical":true}', depth: 3, task_delay: 30)
    original = { payload: " { \"#{marker}\" : true } ", depth: 1, task_delay: 5 }
    canonical = task.values.slice(:payload, :depth, :task_delay)
    Legion::Data::Model::TaskerDelayedDispatchBackup.insert(task_id:          task.id,
                                                            original_values:  Legion::JSON.dump(original),
                                                            canonical_values: Legion::JSON.dump(canonical))
    [task, original, canonical]
  end

  def eager_bindings
    Legion::Data::Models.send(:shared_bindings).keys.to_h do |model|
      [model.name, Object.const_source_location(model.name).first]
    end
  end

  def expect_restore_conflict(message:, **, &)
    expect(&).to raise_error do |error|
      native = error.is_a?(Sequel::DatabaseError) ? error.wrapped_exception : error
      expect(native).to be_a(ArgumentError)
      expect(native.message).to match(message)
    end
  end

  it 'retains exact task IDs and payload bytes and removes only restored backup rows' do
    expect(@database.table_exists?(:tasker_delayed_dispatch_backups)).to be(false)
    create_tasker_schema
    task, original, = seed_backup
    id = task.id
    backup = Legion::Data::Model::TaskerDelayedDispatchBackup[task_id: id]
    expect(backup.task.id).to eq(id)

    expect(described_class.restore_delayed_dispatch_backups!(operation: 'historical_restore')).to eq(restored: 1)
    expect(task.refresh.id).to eq(id)
    expect(task.values).to include(original.merge(status: 'task.delayed'))
    expect(Legion::Data::Model::TaskerDelayedDispatchBackup.count).to eq(0)
    expect(described_class.restore_delayed_dispatch_backups!).to eq(restored: 0)
  end

  it 'refuses a changed task without rewriting it or deleting its backup' do
    create_tasker_schema
    changed, = seed_backup(marker: 'second')
    changed.update(status: 'task.queued')
    expect_restore_conflict(message: /task #{changed.id}/) { described_class.restore_delayed_dispatch_backups! }
    expect(changed.refresh.status).to eq('task.queued')
    expect(Legion::Data::Model::TaskerDelayedDispatchBackup.count).to eq(1)
  end

  it 'retains missing-task, unrepresentable-column and historical dispatched backups' do
    create_tasker_schema
    task, original, canonical = seed_backup
    backups = Legion::Data::Model::TaskerDelayedDispatchBackup
    backup = backups[task_id: task.id]
    backup.update(original_values: Legion::JSON.dump(original.merge(deadline_at: Time.now)))
    expect_restore_conflict(message: /without columns deadline_at/) { described_class.restore_delayed_dispatch_backups! }
    expect(task.refresh.values).to include(canonical)
    backup.update(original_values: Legion::JSON.dump(original))
    @database.create_table(:task_dispatches, as: backups.select(:task_id))
    expect_restore_conflict(message: /dispatched task #{task.id}/) { described_class.restore_delayed_dispatch_backups! }
    expect(backups.count).to eq(1)
    expect(task.refresh.values).to include(canonical)
    @database.drop_table(:task_dispatches)
    task.delete
    expect_restore_conflict(message: /missing task #{task.id}/) { described_class.restore_delayed_dispatch_backups! }
    expect(backups.count).to eq(1)
  end

  it 'preserves every eager-bound model and never restores through a stale connection after database replacement' do
    before = eager_bindings
    create_tasker_schema
    task, _, canonical = seed_backup
    old_tasks = described_class.dataset
    old_backups = Legion::Data::Model::TaskerDelayedDispatchBackup.dataset
    second = Sequel.sqlite(keep_reference: false)
    Sequel::Migrator.run(second, File.expand_path('../../../lib/legion/data/migrations', __dir__))

    expect(eager_bindings).to eq(before)
    connect(database: second)
    expect(eager_bindings).to eq(before)
    Legion::Data::Models.send(:shared_bindings).each_key { |model| expect(model.db).to equal(second) }
    expect { described_class.restore_delayed_dispatch_backups! }.to raise_error(Sequel::DatabaseError)
    expect(Legion::Data::Model::TaskerDelayedDispatchBackup.db).to equal(second)
    expect(old_backups.count).to eq(1)
    expect(old_tasks.where(id: task.id).first.values).to include(canonical)

    create_tasker_schema(database: second)
    replacement, original, = seed_backup(marker: 'replacement')
    expect(replacement.id).to eq(task.id)
    expect(described_class.restore_delayed_dispatch_backups!).to eq(restored: 1)
    expect(replacement.refresh.values).to include(original)
    expect(old_tasks.where(id: task.id).first.values).to include(canonical)
    expect(old_backups.count).to eq(1)
  ensure
    connect(database: @database) if @database
    second&.disconnect
  end
end
