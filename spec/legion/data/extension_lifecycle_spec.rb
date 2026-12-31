# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Native shared extension lifecycle' do
  around do |example|
    original = Legion::Data.connection
    @databases = []
    use_fresh_database
    example.run
  ensure
    Legion::Data::Connection.sequel = original
    Legion::Data::Models.load
    @databases.each(&:disconnect)
  end

  def use_fresh_database(**)
    database = Sequel.sqlite(keep_reference: false)
    @databases << database
    Sequel::Migrator.run(database, File.expand_path('../../../lib/legion/data/migrations', __dir__))
    Legion::Data::Connection.sequel = database
    Legion::Data::Models.load
    database
  end

  def migrate_owner(target: nil, **)
    Legion::Data::Migration.migrate_extension(path: File.expand_path('../../fixtures/extension/migrations', __dir__),
                                              namespace: 'Legion::Extensions::NativeOwnerFixture', name: 'native_owner_fixture', target: target)
  end

  def load_owner(directory: 'models', **)
    Legion::Data::Models.load_extension(path:      File.expand_path("../../fixtures/extension/#{directory}", __dir__),
                                        namespace: 'Legion::Data::Model::ExtensionFixture')
  end

  it 'uses the original extension receipt, IDs and flags for upgrade, repeat and rollback' do
    model = Legion::Data::Model::Extension
    receipt = model.create(name: 'native_owner_fixture', namespace: 'Legion::Extensions::NativeOwnerFixture', active: false)
    id = receipt.id
    expect(migrate_owner).to eq(1)
    expect(receipt.refresh.values).to include(id: id, schema_version: 1, active: false)
    expect(migrate_owner).to eq(1)
    load_owner
    widget = Legion::Data::Model::ExtensionFixture::Widget
    widget.create(value: 'retained')
    expect(widget.matching(value: 'retained').first).to include(value: 'retained')
    expect(migrate_owner(target: 0)).to eq(0)
    expect(receipt.refresh.values).to include(id: id, schema_version: 0, active: false)
    expect(model.where(namespace: receipt.namespace).count).to eq(1)
  end

  it 'rebinds required and previously loaded optional names without changing their owner or leaking old rows' do
    migrate_owner
    first = Legion::Data.connection
    first.create_table(:native_owner_optional_widgets) { primary_key :id }
    load_owner
    load_owner(directory: 'optional_models')
    widget = Legion::Data::Model::ExtensionFixture::Widget
    optional = Legion::Data::Model::ExtensionFixture::OptionalWidget
    widget.create(value: 'first')
    old_relation = widget.dataset
    second = use_fresh_database
    migrate_owner
    names = load_owner
    expect(names).to include(widget.name, optional.name)
    expect(widget.db).to equal(second)
    expect(optional.db).to equal(second)
    expect(widget.count).to eq(0)
    expect { optional.count }.to raise_error(Sequel::DatabaseError)
    widget.create(value: 'second')
    expect(widget.matching(value: 'second').length).to eq(1)
    expect(old_relation.naked.all.map { |row| row[:value] }).to eq(['first'])
  end

  it 'surfaces an absent required schema on the new database rather than using an old dataset' do
    migrate_owner
    load_owner
    widget = Legion::Data::Model::ExtensionFixture::Widget
    widget.create(value: 'original')
    second = use_fresh_database
    expect { load_owner }.to raise_error(Sequel::DatabaseError)
    expect(widget.db).to equal(second)
    expect { widget.count }.to raise_error(Sequel::DatabaseError)
    migrate_owner
    load_owner
    expect(widget.count).to eq(0)
  end

  it 'keeps Tasker joins on the receiver database and preserves routing, activation and delayed projections' do
    migrate_owner
    load_owner
    models = Legion::Data::Model
    extension = models::Extension.create(name: 'query_fixture', namespace: 'QueryFixture', exchange: 'query')
    runner = models::Runner.create(extension_id: extension.id, name: 'run', namespace: 'QueryFixture::Runner', queue: 'jobs', routing_key: 'exact.route')
    trigger = models::Function.create(runner_id: runner.id, name: 'trigger')
    action = models::Function.create(runner_id: runner.id, name: 'action')
    chain = models::Chain.create(name: 'retained')
    relationship = models::Relationship.create(trigger_id: trigger.id, action_id: action.id, chain_id: chain.id, delay: 17)
    task = models::Task.create(status: 'task.delayed', function_id: action.id, relationship_id: relationship.id)
    queries = models::ExtensionFixture

    expect(queries::Function.runner_function(runner_class: runner.namespace, function: :trigger)).to eq(
      function_id: trigger.id, runner_id: runner.id, namespace: runner.namespace
    )
    expect(queries::Relationship.task_targets(trigger_id: trigger.id)).to contain_exactly(
      include(relationship_id: relationship.id, runner_id: runner.id, routing_key: 'exact.route', function: 'action', exchange: 'query')
    )
    expect(queries::Task.delayed_with_targets).to contain_exactly(
      include(id: task.id, relationship_delay: 17, chain_id: chain.id, function_name: 'action', runner_class: runner.namespace)
    )
    action.update(remote_invocable: false)
    expect(queries::Relationship.task_targets(trigger_id: trigger.id)).to eq([])
    runner.update(active: false)
    expect(queries::Function.runner_function(runner_class: runner.namespace, function: 'trigger')).to include(function_id: trigger.id)

    first = models::Task.dataset
    use_fresh_database
    migrate_owner
    load_owner
    Legion::Data::Connection.sequel = first.db
    Legion::Data::Models.load
    expect(models::Task.where(id: task.id).count).to eq(1)
    expect(queries::Function.runner_function(runner_class: runner.namespace, function: 'trigger')).to be_nil
    expect(queries::Task.delayed_with_targets).to eq([])
    expect(first.where(id: task.id).count).to eq(1)
  end

  it 'bounds due and cancellation reads and excludes schedule references before applying purge limits' do
    migrate_owner
    load_owner
    task = Legion::Data::Model::ExtensionFixture::Task
    now = Time.now
    parent = task.create(status: 'task.running', cancelled_at: now)
    future = task.create(status: 'task.delayed', created: now, task_delay: 3600, payload: '{}')
    due = task.create(status: 'task.delayed', created: now - 40, payload: '{"delay":30}')
    cancelled_parent = task.create(status: 'task.delayed', parent_id: parent.id, created: now, task_delay: 3600, payload: '{}')
    queued = task.create(status: 'task.queued', created: now - 100, task_delay: 0, payload: '{}')
    arguments = { now: now, default_delay: 60, stopped_parent_statuses: ['task.failed'] }
    expect(task.pending_delayed(**arguments, limit: 0)).to eq([])
    expect(task.pending_delayed(**arguments, limit: 1).map { |row| row[:id] }).to eq([due.id])
    rows = task.pending_delayed(**arguments, limit: 20)
    expect(rows.map { |row| row[:id] }).to eq([due.id, cancelled_parent.id])
    expect(rows.last).to include(parent_status: 'task.running', parent_cancelled_at: parent.cancelled_at)
    expect(rows.map { |row| row[:id] }).not_to include(future.id, queued.id)

    referenced = task.create(status: 'task.completed', created: now - 200)
    ordinary = task.create(status: 'task.completed', created: now - 100)
    database = Legion::Data.connection
    database.create_table(:schedule_logs) { Integer :task_id }
    database[:schedule_logs].insert(task_id: referenced.id)
    expect(task.purge_candidates(cutoff: now, statuses: ['task.completed'], limit: 1)).to eq([ordinary.id])
    expect(task.purge_candidates(cutoff: now, statuses: ['task.completed'], limit: 0)).to eq([])
    expect { task.purge_candidates(cutoff: now, statuses: ['task.completed'], limit: -1) }.to raise_error(ArgumentError)
    expect { task.pending_delayed(**arguments, limit: -1) }.to raise_error(ArgumentError)
  end
end

RSpec.describe Legion::Data::Model::Task, 'delayed reads on the configured suite adapter' do
  it 'uses native adapter date arithmetic and preserves explicit zero delay over payload/default values' do
    now = Time.now
    ids = []
    due = described_class.create(status: 'task.delayed', created: now - 10, task_delay: 0, payload: '{"delay":3600}')
    ids << due.id
    future = described_class.create(status: 'task.delayed', created: now, task_delay: 3600, payload: '{"delay":0}')
    ids << future.id
    fallback = described_class.create(status: 'task.delayed', created: now - 120, payload: '{}')
    ids << fallback.id
    rows = described_class.pending_delayed(now: now, limit: 10_000, default_delay: 60, stopped_parent_statuses: [])
    expect(rows.map { |row| row[:id] }).to include(due.id, fallback.id)
    expect(rows.map { |row| row[:id] }).not_to include(future.id)
  ensure
    described_class.where(id: ids).delete if ids
  end
end
