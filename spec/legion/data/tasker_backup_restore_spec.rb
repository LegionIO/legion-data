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

  it 'retries an actual committed restore after backup deletion fails without accepting changed state or dispatches' do
    create_tasker_schema
    task, original, = seed_backup
    @database.run(<<~SQL)
      CREATE TRIGGER reject_backup_delete BEFORE DELETE ON tasker_delayed_dispatch_backups
      BEGIN SELECT RAISE(ABORT, 'synthetic backup delete failure'); END
    SQL
    expect { described_class.restore_delayed_dispatch_backups! }.to raise_error(Sequel::DatabaseError, /synthetic backup delete failure/)
    expect(task.refresh.values).to include(original)
    backups = Legion::Data::Model::TaskerDelayedDispatchBackup
    expect(backups.count).to eq(1)
    @database.run('DROP TRIGGER reject_backup_delete')
    @database.create_table(:task_dispatches, as: backups.select(:task_id))
    expect_restore_conflict(message: /dispatched task/) { described_class.restore_delayed_dispatch_backups! }
    @database.drop_table(:task_dispatches)
    task.update(payload: 'conflict')
    expect_restore_conflict(message: /changed or missing task/) { described_class.restore_delayed_dispatch_backups! }
    expect(backups.count).to eq(1)
    task.update(original)
    expect(described_class.restore_delayed_dispatch_backups!).to eq(restored: 1)
    expect(task.refresh.values).to include(original)
    expect(backups.count).to eq(0)
    expect(described_class.restore_delayed_dispatch_backups!).to eq(restored: 0)
  end

  it 'requires the entire exact post-write state and keeps omitted fields distinct from saved nils' do
    create_tasker_schema
    task, original, canonical = seed_backup
    backup = Legion::Data::Model::TaskerDelayedDispatchBackup[task_id: task.id]
    sparse = original.except(:task_delay)
    backup.update(original_values: Legion::JSON.dump(sparse))
    expected = canonical.merge(sparse)
    task.update(expected.merge(task_delay: nil))
    expect_restore_conflict(message: /changed or missing task/) { described_class.restore_delayed_dispatch_backups! }
    expect(backup.refresh[:original_values]).to eq(Legion::JSON.dump(sparse))
    task.update(expected)
    expect(described_class.restore_delayed_dispatch_backups!).to eq(restored: 1)
    expect(task.refresh[:task_delay]).to eq(canonical[:task_delay])
  end

  it 'checks current task state again in the backup DELETE when it changes after the restore statement' do
    create_tasker_schema
    task, = seed_backup
    @database.run(<<~SQL)
      CREATE TRIGGER change_restored_task AFTER UPDATE ON tasks
      BEGIN UPDATE tasks SET status = 'task.queued' WHERE id = NEW.id; END
    SQL
    expect_restore_conflict(message: /Cannot remove changed or dispatched backup/) { described_class.restore_delayed_dispatch_backups! }
    expect(task.refresh.status).to eq('task.queued')
    expect(Legion::Data::Model::TaskerDelayedDispatchBackup.count).to eq(1)
  end

  it 'restores offset timestamps and refuses a changed deadline after an interrupted cleanup' do
    @database.alter_table(:tasks) { add_column :deadline_at, DateTime }
    described_class.set_dataset(@database[:tasks])
    create_tasker_schema
    task, original, canonical = seed_backup
    original = original.merge(deadline_at: '2026-12-31T14:00:00-05:00')
    # The original writer normalized the canonical deadline before both the
    # task update and journal serialization. Preserve that supported shape.
    canonical = canonical.merge(deadline_at: Time.iso8601('2027-01-01T02:00:00+05:30').getlocal)
    task.update(deadline_at: canonical[:deadline_at])
    backup = Legion::Data::Model::TaskerDelayedDispatchBackup[task_id: task.id]
    backup.update(original_values: Legion::JSON.dump(original), canonical_values: Legion::JSON.dump(canonical))
    @database.run(<<~SQL)
      CREATE TRIGGER reject_backup_delete BEFORE DELETE ON tasker_delayed_dispatch_backups
      BEGIN SELECT RAISE(ABORT, 'synthetic deadline cleanup failure'); END
    SQL
    expect { described_class.restore_delayed_dispatch_backups! }.to raise_error(Sequel::DatabaseError, /synthetic deadline cleanup failure/)
    expect(task.refresh[:deadline_at]).to eq(Time.iso8601(original[:deadline_at]).getlocal)
    @database.run('DROP TRIGGER reject_backup_delete')
    task.update(deadline_at: nil)
    expect_restore_conflict(message: /changed or missing task/) { described_class.restore_delayed_dispatch_backups! }
    task.update(deadline_at: Time.iso8601(original[:deadline_at]).getlocal)
    expect(described_class.restore_delayed_dispatch_backups!).to eq(restored: 1)
    expect(task.refresh[:deadline_at]).to eq(Time.iso8601(original[:deadline_at]).getlocal)
  end

  it 'propagates native malformed JSON and missing-payload errors without modifying the task or deleting its receipt' do
    create_tasker_schema
    task, _, canonical = seed_backup
    backups = Legion::Data::Model::TaskerDelayedDispatchBackup
    backups.where(task_id: task.id).update(original_values: '{')
    expect { described_class.restore_delayed_dispatch_backups! }.to raise_error(Legion::JSON::ParseError)
    expect(task.refresh.values).to include(canonical)
    expect(backups.count).to eq(1)
    backups.where(task_id: task.id).update(original_values: Legion::JSON.dump({ depth: 1 }))
    expect { described_class.restore_delayed_dispatch_backups! }.to raise_error(KeyError, /payload/)
    expect(task.refresh.values).to include(canonical)
    expect(backups.count).to eq(1)
  end

  it 'refuses stale Task bindings before changing either database or backup dataset' do
    create_tasker_schema
    task, _, canonical = seed_backup
    second = Sequel.sqlite(keep_reference: false)
    Legion::Data::Connection.sequel = second
    expect { described_class.restore_delayed_dispatch_backups! }.to raise_error(Sequel::Error, /Core models must be loaded/)
    expect(Legion::Data::Model::TaskerDelayedDispatchBackup.db).to equal(@database)
    expect(task.refresh.values).to include(canonical)
    expect(Legion::Data::Model::TaskerDelayedDispatchBackup.count).to eq(1)
    expect(second.tables).to eq([])
  ensure
    Legion::Data::Connection.sequel = @database
    second&.disconnect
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
