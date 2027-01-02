# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Data::Model::Function, '.active_runner_function' do
  around do |example|
    database = Sequel.sqlite(keep_reference: false)
    Sequel::Migrator.run(database, File.expand_path('../../../../lib/legion/data/migrations', __dir__))
    originals = [described_class, Legion::Data::Model::Runner, Legion::Data::Model::Extension].to_h { |model| [model, model.dataset] }
    originals.each_key { |model| model.set_dataset(database[model.table_name]) }
    example.run
  ensure
    originals&.each { |model, dataset| model.set_dataset(dataset) }
    database&.disconnect
  end

  def registration(tenant_id: 'one', **)
    extension = Legion::Data::Model::Extension.create(name: "lookup-#{Legion::Data::Model::Extension.count}",
                                                      namespace: 'LookupFixture', tenant_id: tenant_id)
    runner = Legion::Data::Model::Runner.create(extension_id: extension.id, namespace: 'LookupFixture::Runner', tenant_id: tenant_id)
    function = described_class.create(runner_id: runner.id, name: 'construct', tenant_id: tenant_id)
    [function, runner, extension]
  end

  def lookup(**)
    described_class.active_runner_function(runner_class: 'LookupFixture::Runner', function: :construct, **)
  end

  it 'returns only the exact plain routing Hash from the receiver database' do
    function, runner, = registration
    expect(lookup(request_id: 'context')).to eq(function_id: function.id, runner_id: runner.id, namespace: runner.namespace)
    expect(lookup).to be_an_instance_of(Hash)
    expect(lookup(function: 'construct')).to eq(lookup)
  end

  it 'refuses missing names and namespaces' do
    registration
    expect(lookup(function: :missing)).to be_nil
    expect(lookup(runner_class: 'Missing::Runner')).to be_nil
  end

  [nil, ''].product(%i[runner_class function]).each do |missing, key|
    it "refuses #{key} of #{missing.inspect}" do
      registration
      expect(lookup(**{ key => missing })).to be_nil
    end
  end

  %i[function runner extension].each_with_index do |component, index|
    it "refuses a disabled #{component} while preserving the legacy lookup" do
      rows = registration
      rows[index].update(active: false)
      expect(lookup).to be_nil
      expect(described_class.runner_function(runner_class: rows[1].namespace, function: :construct)).to include(function_id: rows[0].id)
    end

    it "requires an explicit tenant to match the #{component}" do
      rows = registration
      rows[index].update(tenant_id: 'other')
      expect(lookup(tenant_id: 'one')).to be_nil
    end
  end

  it 'refuses duplicate runner registrations even within one extension' do
    function, runner, = registration
    duplicate = Legion::Data::Model::Runner.create(extension_id: runner.extension_id, name: 'duplicate', namespace: runner.namespace, tenant_id: 'one')
    described_class.create(runner_id: duplicate.id, name: function.name, tenant_id: 'one')
    expect(lookup).to be_nil
    expect(lookup(tenant_id: 'one')).to be_nil
  end

  it 'refuses duplicate registrations across extensions' do
    registration
    registration
    expect(lookup).to be_nil
  end

  it 'ignores disabled duplicate matches at every level' do
    function, = registration
    3.times do |index|
      rows = registration
      rows[index].update(active: false)
    end
    expect(lookup).to include(function_id: function.id)
  end

  it 'refuses cross-tenant ambiguity unless an explicit complete tenant scope selects one row' do
    one, = registration
    two, = registration(tenant_id: 'two')
    expect(lookup).to be_nil
    expect(lookup(tenant_id: 'one')).to include(function_id: one.id)
    expect(lookup(tenant_id: 'two')).to include(function_id: two.id)
    expect(lookup(tenant_id: 'missing')).to be_nil
  end

  it 'distinguishes omitted tenant scope from explicit null scope' do
    function, = registration
    expect(lookup).to include(function_id: function.id)
    expect(lookup(tenant_id: nil)).to be_nil
    unscoped, = registration(tenant_id: nil)
    expect(lookup).to be_nil
    expect(lookup(tenant_id: nil)).to include(function_id: unscoped.id)
  end
end
