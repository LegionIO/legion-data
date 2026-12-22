# frozen_string_literal: true

require 'spec_helper'
require 'securerandom'

RSpec.describe 'Shared storage models' do
  around do |example|
    Legion::Data.connection.transaction(rollback: :always) { example.run }
  end

  it 'links both trace endpoints by their public IDs' do
    traces = %w[first second].map do |text|
      Legion::Data::Model::Memory::Trace.create(agent_id: 'agent-a', trace_id: SecureRandom.uuid, trace_type: 'observation', content: text)
    end
    link = Legion::Data::Model::Memory::Association.create(trace_id_a: traces.first.trace_id, trace_id_b: traces.last.trace_id)
    expect(link.trace_a).to eq(traces.first)
    expect(link.trace_b).to eq(traces.last)
    expect(traces.first.associations_as_a).to eq([link])
    expect(traces.last.associations_as_b).to eq([link])
  end

  it 'persists tenant quotas, worker metrics, and extension registry statistics' do
    tenant = Legion::Data::Model::Tenant.create(tenant_id: SecureRandom.uuid, max_workers: 4)
    metric = Legion::Data::Model::ValueMetric.create(tenant_id: tenant.tenant_id, worker_id: SecureRandom.uuid,
                                                     metric_name: 'latency', metric_type: 'duration', value: 1.2)
    extension = Legion::Data::Model::ExtensionRegistry.create(name: SecureRandom.uuid, module_name: 'Example')
    Legion::Data::Model::ExtensionRegistry.where(id: extension.id).update(invocation_count: 3)
    expect(tenant.refresh.max_workers).to eq(4)
    expect(metric.refresh.value).to be_within(0.001).of(1.2)
    expect(extension.refresh.invocation_count).to eq(3)
  end

  it 'preserves archive boundaries and integrity metadata' do
    manifest = Legion::Data::Model::AuditArchiveManifest.create(
      tier: 'cold', storage_url: 'file:///archive', start_date: Time.utc(2026, 1, 1), end_date: Time.utc(2026, 2, 1),
      entry_count: 2, checksum: 'a' * 64, first_hash: 'b' * 64, last_hash: 'c' * 64
    )
    expect(manifest.refresh.values).to include(entry_count: 2, first_hash: 'b' * 64, last_hash: 'c' * 64)
  end
end
