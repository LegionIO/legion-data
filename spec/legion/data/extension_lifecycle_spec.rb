# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'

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

  it 'loads an absent overridden namespace before evaluating its actual public receiver once and preserves reconnects' do
    require File.expand_path('../../fixtures/deferred_extension/descriptor', __dir__)
    migrate_owner
    descriptor = Legion::Extensions::DeferredFixture::Data
    expect { descriptor.models_class }.to raise_error(NameError)
    path = File.expand_path('../../fixtures/deferred_extension/models', __dir__)
    calls = 0
    loaded = Legion::Data::Models.load_extension(path: path) do
      calls += 1
      descriptor.models_class
    end
    expect(calls).to eq(1)
    owner = descriptor.models_class
    expect(loaded).to eq(["#{owner.name}::Widget"])
    expect(descriptor.const_defined?(:Model, false)).to be(false)
    owner::Widget.create(value: 'first')
    first = owner::Widget.dataset
    use_fresh_database
    migrate_owner
    Legion::Data::Models.load_extension(path: path) do
      calls += 1
      descriptor.models_class
    end
    expect(calls).to eq(2)
    expect(owner::Widget.values_for_owner).to eq([])
    owner::Widget.create(value: 'second')
    expect(owner::Widget.values_for_owner).to eq(['second'])
    expect(first.naked.all.map { |row| row[:value] }).to eq(['first'])
  end

  it 'preserves the native default receiver whose Model namespace exists only after requiring its files' do
    require File.expand_path('../../fixtures/deferred_extension/descriptor', __dir__)
    migrate_owner
    descriptor = Legion::Extensions::DefaultDeferredFixture::Data
    expect { descriptor.models_class }.to raise_error(NameError)
    path = File.expand_path('../../fixtures/default_deferred_extension/models', __dir__)
    loaded = Legion::Data::Models.load_extension(path: path) { descriptor.models_class }
    owner = descriptor.models_class
    expect(loaded).to eq(["#{owner.name}::Widget"])
    owner::Widget.create(value: 'default')
    expect(owner::Widget.first.value).to eq('default')

    # Existing explicit callers continue to select their supplied namespace;
    # an accompanying block had no meaning before the deferred route existed.
    expect(Legion::Data::Models.load_extension(path: path, namespace: owner) { raise 'unexpected receiver evaluation' }).to eq(loaded)
    expect(Legion::Data::Models.load_extension(path: path, namespace: owner.name)).to eq(loaded)
  end

  it 'checks core setup before invoking a deferred receiver and rejects a missing receiver' do
    path = File.expand_path('../../fixtures/deferred_extension/models', __dir__)
    expect { Legion::Data::Models.load_extension(path: path) }.to raise_error(ArgumentError, /namespace or receiver/)
    original = Legion::Data::Connection.sequel
    Legion::Data::Connection.sequel = nil
    calls = 0
    expect do
      Legion::Data::Models.load_extension(path: path) { calls += 1 }
    end.to raise_error(Sequel::Error, /Core models must be loaded/)
    expect(calls).to eq(0)
  ensure
    Legion::Data::Connection.sequel = original if original
  end

  it 'leaves receipts and schema untouched for owners without migration files and accepts unrelated context' do
    before = Legion::Data::Model::Extension.count
    Dir.mktmpdir('data-empty-migrations') do |directory|
      [directory, File.join(directory, 'absent')].each do |path|
        expect(Legion::Data::Migration.migrate_extension(path: path, namespace: 'EmptyOwner', name: 'empty', correlation_id: 'context')).to be_nil
      end
    end
    expect(Legion::Data::Model::Extension.count).to eq(before)
    expect(Legion::Data::Migration.migrate_extension(path: File.expand_path('../../fixtures/extension/migrations', __dir__),
                                                     namespace: 'Legion::Extensions::NativeOwnerFixture', name: 'native_owner_fixture',
                                                     correlation_id: 'context')).to eq(1)
  end

  it 'rejects ambiguous namespace receipts without selecting or rewriting either history' do
    model = Legion::Data::Model::Extension
    namespace = 'Legion::Extensions::NativeOwnerFixture'
    model.insert(name: 'native_owner_fixture', namespace: namespace, schema_version: 0, active: false)
    model.insert(name: 'old_name', namespace: namespace, schema_version: 1, active: true)
    before = model.where(namespace: namespace).order(:id).naked.all
    expect { migrate_owner }.to raise_error(Sequel::Migrator::Error, /Multiple migration receipts/)
    expect(model.where(namespace: namespace).order(:id).naked.all).to eq(before)
    expect(Legion::Data.connection.table_exists?(:native_owner_widgets)).to be(false)
  end

  it 'refuses partial core reconnects before owner binding, journal changes or schema writes' do
    migrate_owner
    load_owner
    widget = Legion::Data::Model::ExtensionFixture::Widget
    widget.create(value: 'original')
    first = Legion::Data.connection
    second = Sequel.sqlite(keep_reference: false)
    @databases << second
    Sequel::Migrator.run(second, File.expand_path('../../../lib/legion/data/migrations', __dir__))
    Legion::Data::Connection.sequel = second
    expect { load_owner }.to raise_error(Sequel::Error, /Core models must be loaded/)
    expect { migrate_owner }.to raise_error(Sequel::Error, /Core models must be loaded/)
    expect(widget.db).to equal(first)
    expect(second.table_exists?(:native_owner_widgets)).to be(false)
    expect(second[:extensions].where(namespace: 'Legion::Extensions::NativeOwnerFixture').count).to eq(0)

    # A core class alone can have changed datasets before the full lifecycle
    # completes. Its current db is not sufficient evidence of coherent setup.
    Legion::Data::Model::Extension.set_dataset(second[:extensions])
    expect { load_owner }.to raise_error(Sequel::Error, /Core models must be loaded/)
    expect { migrate_owner }.to raise_error(Sequel::Error, /Core models must be loaded/)
    second.rename_table(:functions, :unavailable_functions)
    expect { Legion::Data::Models.load }.to raise_error(Sequel::DatabaseError)
    expect(Legion::Data::Model::Extension.db).to equal(second)
    expect(Legion::Settings[:data][:models][:loaded]).to be(false)
    expect { load_owner }.to raise_error(Sequel::Error, /Core models must be loaded/)
    expect { migrate_owner }.to raise_error(Sequel::Error, /Core models must be loaded/)
    expect(second.table_exists?(:native_owner_widgets)).to be(false)
    expect(second[:extensions].where(namespace: 'Legion::Extensions::NativeOwnerFixture').count).to eq(0)
    expect(widget.db).to equal(first)
    second.rename_table(:unavailable_functions, :functions)
    Legion::Data::Models.load
    migrate_owner
    load_owner
    expect(widget.db).to equal(second)
    expect(widget.count).to eq(0)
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

  it 'accepts supported legacy numeric-string delays and keeps ordinary fleet rows across tenants' do
    now = Time.now
    ids = %w[tenant-one tenant-two].map do |tenant|
      described_class.insert(status: 'task.delayed', created: now - 120, payload: '{"delay":"30.5"}', tenant_id: tenant)
    end
    future = described_class.insert(status: 'task.delayed', created: now, payload: '{"delay":"3600"}', tenant_id: 'tenant-three')
    ids << future
    reservation = described_class.insert(status: 'task.dispatching', created: now - 120, task_delay: 0, idempotency_key: 'held')
    ids << reservation
    rows = described_class.pending_delayed(now: now, limit: 10_000, default_delay: 60, stopped_parent_statuses: [])
    expect(rows.map { |row| row[:id] }).to include(*ids.first(2))
    expect(rows.map { |row| row[:id] }).not_to include(future, reservation)
  ensure
    described_class.where(id: ids).delete if ids
  end
end
