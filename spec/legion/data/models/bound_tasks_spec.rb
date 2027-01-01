# frozen_string_literal: true

require 'spec_helper'
require 'timeout'

RSpec.describe Legion::Data::Model::Task, 'bound submission persistence' do
  before do
    @extension = Legion::Data::Model::Extension.create(name: "bound-#{object_id}", namespace: "BoundFixture#{object_id}",
                                                       exchange: 'bound', tenant_id: 'tenant-one')
    @runner = Legion::Data::Model::Runner.create(extension_id: @extension.id, name: 'bound', namespace: 'BoundFixture::Runner',
                                                 queue: 'bound', routing_key: 'bound.run', tenant_id: 'tenant-one')
    @root = Legion::Data::Model::Function.create(runner_id: @runner.id, name: 'root', description: 'root definition',
                                                 definition: '{"required":["value"]}', tenant_id: 'tenant-one')
    @action = Legion::Data::Model::Function.create(runner_id: @runner.id, name: 'action', tenant_id: 'tenant-one')
    @chain = Legion::Data::Model::Chain.create(name: "bound-#{object_id}")
    @edge = Legion::Data::Model::Relationship.create(chain_id: @chain.id, trigger_id: @root.id, action_id: @action.id)
    @inactive = Legion::Data::Model::Relationship.create(chain_id: @chain.id, trigger_id: @root.id, action_id: @action.id, active: false)
  end

  after do
    function_ids = [@root&.id, @action&.id].compact
    described_class.where(function_id: function_ids).delete unless function_ids.empty?
    Legion::Data::Model::Relationship.where(chain_id: @chain.id).delete if @chain
    @root&.delete
    @action&.delete
    @runner&.delete
    @extension&.delete
    @chain&.delete
    @peer_database&.disconnect
    @other_database&.disconnect
  end

  def submission_key(label: 'root', **)
    described_class.idempotency_key_for({ tasker: label, function_id: @root.id, tenant_id: 'tenant-one' })
  end

  def task_values(**)
    { function_id: @root.id, status: 'task.queued', payload: '{"binding":{"root":true}}',
      function_args: ' { "value" : 1 } ', tenant_id: 'tenant-one', depth: 0 }
  end

  def graph_snapshot(models: Legion::Data::Model, root: @root, chain: @chain, **)
    relationships = models::Relationship.where(chain_id: chain.id).order(:id).naked.all.map do |row|
      row.slice(:id, :trigger_id, :action_id, :name, :status, :relationship_type, :options, :delay, :chain_id, :debug,
                :allow_new_chains, :conditions, :transformation, :active, :engine)
    end
    function_ids = [root.id, *relationships.flat_map { |row| row.values_at(:trigger_id, :action_id) }].compact.uniq
    functions = models::Function.where(id: function_ids).order(:id).naked.all.map do |row|
      row.slice(:id, :name, :description, :active, :runner_id, :args, :remote_invocable, :component_type, :definition, :tenant_id)
    end
    runners = models::Runner.where(id: functions.map { |row| row[:runner_id] }).order(:id).naked.all.map do |row|
      row.slice(:id, :extension_id, :name, :namespace, :active, :queue, :uri, :routing_key, :tenant_id)
    end
    extensions = models::Extension.where(id: runners.map { |row| row[:extension_id] }).order(:id).naked.all.map do |row|
      row.slice(:id, :active, :name, :namespace, :exchange, :uri, :schema_version, :tenant_id)
    end
    { root_function_id: root.id, chain: chain.refresh.values.slice(:id, :name, :active), relationships: relationships,
      functions: functions, runners: runners, extensions: extensions }
  end

  def create_bound(key: submission_key, values: task_values, graph: graph_snapshot, parent: nil, **)
    described_class.create_bound(values: values, bound_submission_key: key, expected_graph: graph, expected_parent: parent)
  end

  def task_snapshot(task:, **)
    task.refresh.values.slice(:id, :function_id, :status, :payload, :function_args, :results, :tenant_id, :cancelled_at,
                              :parent_id, :master_id, :relationship_id, :depth)
  end

  def peer_models(**)
    require File.expand_path('../../../fixtures/bound_tasks/models', __dir__)
    @peer_database = Sequel.connect(described_class.db.opts)
    peer = Legion::Data::Model::BoundTaskFixture
    peer::Task.set_dataset(@peer_database[:tasks])
    peer::Relationship.set_dataset(@peer_database[:relationships])
    peer
  end

  it 'persists one original row and returns it unchanged across statuses on duplicate admission' do
    result = create_bound
    expect(result).to include(success: true, created: true, task: include(bound_submission_key: submission_key))
    id = result[:task][:id]
    described_class.where(id: id).update(status: 'task.completed', results: '{"value":9}')
    before = described_class[id].values
    repeated = create_bound(values: task_values.merge(function_args: '{"different":true}'))
    expect(repeated).to eq(success: true, created: false, task: before)
    expect(described_class.where(bound_submission_key: submission_key).count).to eq(1)
  end

  it 'compares inactive membership, including a newly inserted inactive edge, in the write condition' do
    graph = graph_snapshot
    Legion::Data::Model::Relationship.create(chain_id: @chain.id, trigger_id: @root.id, action_id: @action.id, active: false)
    expect(create_bound(graph: graph)).to eq(success: false, created: false, reason: :precondition_failed)
    expect(described_class.where(function_id: @root.id).count).to eq(0)
  end

  it 'rejects removed membership and changed destination definitions without inserting' do
    graph = graph_snapshot
    @inactive.delete
    expect(create_bound(graph: graph)).to include(success: false, reason: :precondition_failed)
    graph = graph_snapshot
    @root.update(definition: '{"required":["VALUE"]}')
    expect(create_bound(graph: graph)).to include(success: false, reason: :precondition_failed)
    expect(described_class.where(function_id: @root.id).count).to eq(0)
  end

  it 'distinguishes null, empty text, case and trailing bytes in persisted behavior' do
    graph = graph_snapshot
    @inactive.update(options: '')
    expect(create_bound(graph: graph)).to include(success: false, reason: :precondition_failed)
    @inactive.update(options: nil)
    @root.update(description: 'Root definition ')
    expect(create_bound(graph: graph)).to include(success: false, reason: :precondition_failed)
  end

  it 'includes the registered root definition when a chain has no relationships' do
    Legion::Data::Model::Relationship.where(chain_id: @chain.id).delete
    graph = graph_snapshot
    expect(graph[:relationships]).to eq([])
    expect(graph[:functions].map { |row| row[:id] }).to eq([@root.id])
    expect(create_bound(graph: graph)).to include(success: true, created: true)
  end

  it 'refuses incomplete or nonfinite evidence before persistence' do
    graph = graph_snapshot
    graph[:functions].first.delete(:description)
    expect(create_bound(graph: graph)).to eq(success: false, created: false, reason: :unavailable)
    graph = graph_snapshot
    graph[:relationships].first[:delay] = Float::INFINITY
    expect(create_bound(graph: graph)).to include(success: false, reason: :unavailable)
    expect(create_bound(key: '')).to include(success: false, reason: :unavailable)
    expect(described_class.where(function_id: @root.id).count).to eq(0)
  end

  it 'guards the actual retained producing parent and edge while inserting a child' do
    root = create_bound
    parent = described_class[root[:task][:id]]
    parent.update(status: 'task.completed', results: '[{"value":3}]')
    expected_parent = task_snapshot(task: parent)
    values = task_values.merge(function_id: @action.id, parent_id: parent.id, master_id: parent.id,
                               relationship_id: @edge.id, depth: 1, function_args: '{"value":3}')
    key = described_class.idempotency_key_for("task:#{parent.id}:relationship:#{@edge.id}:child:0")
    parent.update(cancelled_at: Time.now)
    expect(create_bound(key: key, values: values, parent: expected_parent)).to include(success: false, reason: :precondition_failed)
    parent.update(cancelled_at: nil)
    result = create_bound(key: key, values: values, parent: expected_parent)
    expect(result).to include(success: true, created: true, task: include(parent_id: parent.id, relationship_id: @edge.id))
  end

  it 'updates exactly the expected row and graph without returning a later read as write custody' do
    result = create_bound
    task = described_class[result[:task][:id]]
    expected = task_snapshot(task: task)
    graph = graph_snapshot
    @inactive.update(delay: 2)
    changed = described_class.update_bound(expected_task: expected, values: { status: 'task.running' }, expected_graph: graph)
    expect(changed).to eq(success: false, changed: false, task_id: task.id, reason: :precondition_failed)
    expect(task.refresh.status).to eq('task.queued')
    changed = described_class.update_bound(expected_task: expected, values: { status: 'task.running' }, expected_graph: graph_snapshot)
    expect(changed).to eq(success: true, changed: true, task_id: task.id)
    expect(task.refresh.status).to eq('task.running')
    expect(described_class.update_bound(expected_task: expected, values: { status: 'task.completed' }, expected_graph: graph_snapshot))
      .to include(success: false, changed: false, reason: :precondition_failed)
  end

  it 'claims and completes the fixed Task despite a later graph change, then refuses replay' do
    task = described_class[create_bound[:task][:id]]
    queued = task_snapshot(task: task)
    claimed_payload = '{"binding":{"root":true},"execution":{"attempt_id":"attempt-1","execution_token":"token-1"}}'
    @inactive.update(options: '{"graph":"changed"}')

    claim = described_class.update_matching(expected_task: queued, values: { status: 'task.running', payload: claimed_payload })
    expect(claim).to eq(success: true, changed: true, task_id: task.id)
    expect(described_class.update_matching(expected_task: queued, values: { status: 'task.running', payload: 'replayed' }))
      .to eq(success: false, changed: false, task_id: task.id, reason: :precondition_failed)

    running = task_snapshot(task: task)
    completed_payload = '{"binding":{"root":true},"execution":{"attempt_id":"attempt-1","execution_token":"token-1","received":true}}'
    expect(described_class.update_matching(expected_task: running, values: { status: 'task.completed', results: '{"ok":true}',
                                                                             payload: completed_payload }))
      .to eq(success: true, changed: true, task_id: task.id)
    expect(described_class.update_matching(expected_task: running, values: { status: 'task.failed', results: '{"ok":false}' }))
      .to eq(success: false, changed: false, task_id: task.id, reason: :precondition_failed)
    expect(task.refresh.values).to include(status: 'task.completed', payload: completed_payload, results: '{"ok":true}',
                                           function_args: queued[:function_args], tenant_id: queued[:tenant_id])
  end

  it 'compares original text bytes, nulls, tenant and cancellation before changing a Task' do
    task = described_class[create_bound[:task][:id]]
    original = task_snapshot(task: task)
    changes = { status: 'task.running', payload: '{"execution":{"attempt_id":"attempt-2","execution_token":"token-2"}}' }
    stale = [original.merge(payload: '{"binding": {"root":true}}'), original.merge(results: ''),
             original.merge(tenant_id: 'tenant-two'), original.merge(function_args: '{"value":1}')]
    stale.each do |snapshot|
      expect(described_class.update_matching(expected_task: snapshot, values: changes))
        .to eq(success: false, changed: false, task_id: task.id, reason: :precondition_failed)
    end
    task.update(cancelled_at: Time.now)
    expect(described_class.update_matching(expected_task: original, values: changes))
      .to eq(success: false, changed: false, task_id: task.id, reason: :precondition_failed)
    expect(task.refresh.status).to eq('task.queued')
  end

  it 'allows exactly one receiver claim on independent PostgreSQL or SQLite connections' do
    task = described_class[create_bound[:task][:id]]
    expected = task_snapshot(task: task)
    peer = peer_models
    ready = Queue.new
    start = Queue.new
    threads = [described_class, peer::Task].each_with_index.map do |model, index|
      Thread.new do
        ready << true
        start.pop
        model.update_matching(expected_task: expected,
                              values:        { status:  'task.running',
                                               payload: "{\"execution\":{\"attempt_id\":\"#{index}\",\"execution_token\":\"token-#{index}\"}}" })
      rescue StandardError => e
        e
      end
    end
    Timeout.timeout(10) { 2.times { ready.pop } }
    2.times { start << true }
    results = Timeout.timeout(15) { threads.map(&:value) }
    expect(results.count { |result| result[:changed] }).to eq(1)
    expect(results.count { |result| result[:reason] == :precondition_failed }).to eq(1)
    expect(task.refresh.status).to eq('task.running')
  ensure
    threads&.each { |thread| thread.join(1) }
  end

  it 'keeps ordinary legacy idempotency reusable and the new identity nullable' do
    first = described_class.create_idempotent(task_values, idempotency_key: 'ordinary-key')
    first.update(status: 'task.completed')
    second = described_class.create_idempotent(task_values, idempotency_key: 'ordinary-key')
    expect(second.id).not_to eq(first.id)
    expect([first[:bound_submission_key], second[:bound_submission_key]]).to eq([nil, nil])
  end

  it 'preserves the new field through the existing native archive copy and restore' do
    result = create_bound
    id = result[:task][:id]
    key = result[:task][:bound_submission_key]
    described_class.where(id: id).update(status: 'completed', created: Time.now - (100 * 86_400))
    expect(Legion::Data::Archival.archive_completed_tasks(days_old: 90)).to include(archived: 1)
    expect(described_class[id]).to be_nil
    archive = Legion::Data::Archival.search(table: :tasks, where: { bound_submission_key: key })
    expect(archive).to contain_exactly(include(original_id: id, bound_submission_key: key))
    expect(Legion::Data::Archival.restore(table: :tasks, ids: [id])).to eq(1)
    expect(described_class[id][:bound_submission_key]).to eq(key)
  end

  it 'uses native uniqueness for two concurrent first admissions on independent connections' do
    peer = peer_models
    graph = graph_snapshot
    key = submission_key
    values = task_values
    ready = Queue.new
    start = Queue.new
    threads = [described_class, peer::Task].map do |model|
      Thread.new do
        ready << true
        start.pop
        model.create_bound(values: values, bound_submission_key: key, expected_graph: graph)
      rescue StandardError => e
        e
      end
    end
    Timeout.timeout(10) { 2.times { ready.pop } }
    2.times { start << true }
    results = Timeout.timeout(15) { threads.map(&:value) }
    expect(results).to all(include(success: true))
    expect(results.count { |result| result[:created] }).to eq(1)
    expect(results.map { |result| result[:task][:id] }.uniq.length).to eq(1)
    expect(described_class.where(bound_submission_key: key).count).to eq(1)
  ensure
    threads&.each { |thread| thread.join(1) }
  end

  it 'evaluates complete graph membership at the actual INSERT rather than a preceding read' do
    peer = peer_models
    graph = graph_snapshot
    ready = Queue.new
    proceed = Queue.new
    allow(described_class.db).to receive(:execute).and_wrap_original do |original, sql, *args, &block|
      if sql.match?(/\AINSERT INTO ["`]?tasks["`]?\s/)
        ready << true
        proceed.pop
      end
      original.call(sql, *args, &block)
    end
    thread = Thread.new { create_bound(graph: graph) }
    Timeout.timeout(10) { ready.pop }
    peer::Relationship.where(id: @inactive.id).update(delay: 7)
    proceed << true
    result = Timeout.timeout(10) { thread.value }
    expect(result).to eq(success: false, created: false, reason: :precondition_failed)
    expect(described_class.where(function_id: @root.id).count).to eq(0)
  ensure
    proceed << true if proceed
    thread&.join(1)
  end

  it 'guards the producing parent again when advancing a child' do
    parent = described_class[create_bound[:task][:id]]
    parent.update(status: 'task.completed', results: '[3]')
    expected_parent = task_snapshot(task: parent)
    values = task_values.merge(function_id: @action.id, parent_id: parent.id, master_id: parent.id,
                               relationship_id: @edge.id, depth: 1)
    child = create_bound(key: submission_key(label: 'child'), values: values, parent: expected_parent)[:task]
    expected = task_snapshot(task: described_class[child[:id]])
    parent.update(cancelled_at: Time.now)
    result = described_class.update_bound(expected_task: expected, values: { status: 'task.running' },
                                          expected_graph: graph_snapshot, expected_parent: expected_parent)
    expect(result).to include(success: false, changed: false, reason: :precondition_failed)
    expect(described_class[child[:id]].status).to eq('task.queued')
    parent.update(cancelled_at: nil)
    expect(described_class.update_bound(expected_task: expected, values: { status: 'task.running' },
                                        expected_graph: graph_snapshot, expected_parent: expected_parent))
      .to eq(success: true, changed: true, task_id: child[:id])
  end

  it 'preserves precise finite SQLite delay evidence and refuses a quantized ordinary read' do
    skip 'SQLite-specific legacy storage representation' unless described_class.db.database_type == :sqlite

    Legion::Data::Model::Relationship.where(id: @inactive.id).update(delay: 0.5, conditions: '{"fraction":0.125}')
    graph = graph_snapshot
    precise = Legion::Data::Model::Relationship.where(id: @inactive.id).get(Sequel.cast(:delay, Float))
    expect(precise).to eq(0.5)
    row = graph[:relationships].find { |item| item[:id] == @inactive.id }
    if row[:delay] != precise
      expect(create_bound(graph: graph)).to include(success: false, reason: :precondition_failed)
      row[:delay] = precise
    end
    expect(create_bound(graph: graph)).to include(success: true, created: true)
  end

  it 'refuses before persistence when PostgreSQL native INSERT RETURNING is disabled' do
    skip 'PostgreSQL native feature option' unless described_class.db.database_type == :postgres

    original = described_class.dataset
    described_class.set_dataset(original.clone(disable_insert_returning: true))
    expect(create_bound).to eq(success: false, created: false, reason: :unavailable)
    expect(described_class.where(function_id: @root.id).count).to eq(0)
  ensure
    described_class.set_dataset(original) if original
  end

  it 'uses the receiving named Task store without querying the global model store' do
    require File.expand_path('../../../fixtures/bound_tasks/models', __dir__)
    @other_database = Sequel.sqlite(keep_reference: false)
    Sequel::Migrator.run(@other_database, File.expand_path('../../../../lib/legion/data/migrations', __dir__))
    peer = Legion::Data::Model::BoundTaskFixture
    [[peer::Task, :tasks], [peer::Relationship, :relationships], [peer::Chain, :chains],
     [peer::Function, :functions], [peer::Runner, :runners], [peer::Extension, :extensions]].each do |model, table|
      model.set_dataset(@other_database[table])
    end
    extension = peer::Extension.create(name: 'other-store', namespace: 'OtherBoundStore')
    runner = peer::Runner.create(extension_id: extension.id, name: 'other', namespace: 'OtherBoundStore::Runner')
    root = peer::Function.create(runner_id: runner.id, name: 'other', description: 'independent definition')
    chain = peer::Chain.create(name: 'other-store')
    graph = graph_snapshot(models: peer, root: root, chain: chain)
    key = submission_key(label: 'independent-store')
    result = peer::Task.create_bound(values: task_values.merge(function_id: root.id), bound_submission_key: key, expected_graph: graph)
    expect(result).to include(success: true, created: true)
    expect(peer::Task.where(bound_submission_key: key).count).to eq(1)
    expect(described_class.where(bound_submission_key: key).count).to eq(0)
  end

  it 'refuses an unknown persisted behavior column instead of ignoring it' do
    described_class.db.schema(:functions)
    peer_models
    database = @peer_database
    database.alter_table(:functions) { add_column :future_bound_behavior, String }
    expect(create_bound).to eq(success: false, created: false, reason: :unavailable)
    expect(described_class.where(function_id: @root.id).count).to eq(0)
  ensure
    database&.alter_table(:functions) { drop_column :future_bound_behavior }
  end

  it 'evaluates graph changes at the actual UPDATE boundary on an independent connection' do
    task = described_class[create_bound[:task][:id]]
    expected = task_snapshot(task: task)
    graph = graph_snapshot
    peer = peer_models
    ready = Queue.new
    proceed = Queue.new
    allow(described_class.db).to receive(:execute_dui).and_wrap_original do |original, sql, *args, &block|
      if sql.match?(/\AUPDATE ["`]?tasks["`]?\s/)
        ready << true
        proceed.pop
      end
      original.call(sql, *args, &block)
    end
    thread = Thread.new do
      described_class.update_bound(expected_task: expected, values: { status: 'task.running' }, expected_graph: graph)
    end
    Timeout.timeout(10) { ready.pop }
    peer::Relationship.where(id: @inactive.id).update(options: '{"changed":true}')
    proceed << true
    expect(Timeout.timeout(10) { thread.value }).to eq(success: false, changed: false, task_id: task.id, reason: :precondition_failed)
    expect(task.refresh.status).to eq('task.queued')
  ensure
    proceed << true if proceed
    thread&.join(1)
  end

  it 'refuses a filtered graph source that cannot witness inactive membership' do
    model = Legion::Data::Model::Relationship
    original = model.dataset
    model.set_dataset(original.where(active: true))
    expect(create_bound).to eq(success: false, created: false, reason: :unavailable)
    expect(described_class.where(function_id: @root.id).count).to eq(0)
  ensure
    model.set_dataset(original) if original
  end

  it 'refuses a scoped destination rather than hiding retained terminal submissions' do
    original = described_class.dataset
    described_class.set_dataset(original.where(status: 'task.queued'))
    expect(create_bound).to eq(success: false, created: false, reason: :unavailable)
  ensure
    described_class.set_dataset(original) if original
  end

  it 'refuses a nested relationship source that hides added inactive physical members' do
    model = Legion::Data::Model::Relationship
    original = model.dataset
    model.set_dataset(original.where(active: true).from_self(alias: :relationships))
    graph = graph_snapshot
    expect(graph[:relationships].map { |row| row[:id] }).not_to include(@inactive.id)
    original.insert(chain_id: @chain.id, trigger_id: @root.id, action_id: @action.id, active: false)
    result = create_bound(graph: graph)
    aggregate_failures do
      expect(result).to eq(success: false, created: false, reason: :unavailable)
      expect(described_class.where(function_id: @root.id).count).to eq(0)
    end
  ensure
    model.set_dataset(original) if original
  end

  it 'preserves ordinary direct physical identifier sources' do
    model = Legion::Data::Model::Relationship
    original = model.dataset
    model.set_dataset(original.clone(from: [Sequel.identifier(:relationships)]))
    expect(create_bound).to include(success: true, created: true)
  ensure
    model.set_dataset(original) if original
  end

  it 'refuses advancement from a nested source after an inactive physical member changes' do
    task = described_class[create_bound[:task][:id]]
    expected = task_snapshot(task: task)
    model = Legion::Data::Model::Relationship
    original = model.dataset
    model.set_dataset(original.where(active: true).from_self(alias: :relationships))
    graph = graph_snapshot
    original.where(id: @inactive.id).update(delay: 19)
    result = described_class.update_bound(expected_task: expected, values: { status: 'task.running' }, expected_graph: graph)
    aggregate_failures do
      expect(result).to eq(success: false, changed: false, task_id: task.id, reason: :unavailable)
      expect(task.refresh.status).to eq('task.queued')
    end
  ensure
    model.set_dataset(original) if original
  end

  it 'binds the original untouched queued occurrence with one conditional update' do
    original = described_class.create(task_values.merge(idempotency_key: 'ordinary-occurrence'))
    expected = task_snapshot(task: original)
    key = submission_key(label: 'occurrence')
    values = { payload: '{"binding":{"occurrence":true}}', status: 'task.queued' }
    result = described_class.update_bound(expected_task: expected, values: values, expected_graph: graph_snapshot, bound_submission_key: key)
    expect(result).to eq(success: true, changed: true, task_id: original.id)
    expect(original.refresh.values).to include(id: expected[:id], bound_submission_key: key, idempotency_key: 'ordinary-occurrence')
    expect(described_class.where(function_id: @root.id).count).to eq(1)
    expect(described_class.update_bound(expected_task: expected, values: values, expected_graph: graph_snapshot, bound_submission_key: key))
      .to include(success: false, changed: false, reason: :precondition_failed)
    current = task_snapshot(task: original)
    expect(described_class.update_bound(expected_task: current, values: values, expected_graph: graph_snapshot,
                                        bound_submission_key: submission_key(label: 'replacement')))
      .to include(success: false, changed: false, reason: :precondition_failed)
    expect(original.refresh[:bound_submission_key]).to eq(key)
  end

  it 'refuses stale, mismatched or colliding occurrence adoption without changing either row' do
    retained = create_bound[:task]
    original = described_class.create(task_values.merge(idempotency_key: 'second-occurrence'))
    before = original.refresh.values.dup
    expected = task_snapshot(task: original)
    values = { payload: '{"binding":{"occurrence":true}}' }
    collision = described_class.update_bound(expected_task: expected, values: values, expected_graph: graph_snapshot,
                                             bound_submission_key: retained[:bound_submission_key])
    expect(collision).to include(success: false, changed: false, reason: :precondition_failed)
    expect(original.refresh.values).to eq(before)
    wrong = expected.merge(function_args: '{"wrong":true}')
    expect(described_class.update_bound(expected_task: wrong, values: values, expected_graph: graph_snapshot,
                                        bound_submission_key: submission_key(label: 'fresh-occurrence')))
      .to include(success: false, changed: false, reason: :precondition_failed)
    original.update(status: 'task.cancelled')
    expect(described_class.update_bound(expected_task: expected, values: values, expected_graph: graph_snapshot,
                                        bound_submission_key: submission_key(label: 'fresh-occurrence')))
      .to include(success: false, changed: false, reason: :precondition_failed)
    expect(original.refresh[:bound_submission_key]).to be_nil
    expect(described_class[retained[:id]].values).to eq(retained)
  end
end
