# frozen_string_literal: true

require 'spec_helper'
require 'securerandom'
require 'logger'
require 'stringio'

RSpec.describe 'Apollo model writes' do
  let(:entries) { Legion::Data::Model::Apollo::Entry }
  let(:expertise) { Legion::Data::Model::Apollo::Expertise }
  let(:started) { Time.local(2026, 12, 30, 12) }

  around do |example|
    Legion::Data.connection.transaction(rollback: :always) { example.run }
  end

  def entry(**attributes)
    Legion::Data::Model::Apollo::Entry.dataset.insert(
      { content: 'Knowledge', content_type: 'fact', source_agent: 'writer', confidence: 0.5, access_count: 0 }.merge(attributes)
    )
  end

  def skill(agent_id: SecureRandom.uuid, domain: 'ruby', **attributes)
    row = { agent_id: agent_id, domain: domain, entry_count: 2, proficiency: 0.4, last_active_at: started - 1 }.merge(attributes)
    id = Legion::Data::Model::Apollo::Expertise.dataset.insert(row)
    Legion::Data::Model::Apollo::Expertise.where(id: id).naked.first
  end

  it 'reinforces stored values on the selected current owner scope and returns the update count' do
    id = entry(access_scope: 'private', identity_principal_id: 41)
    other = entry(access_scope: 'private', identity_principal_id: 42)
    stale = entries.where(id: id).naked.first
    scope = entries.where(id: [id, other], status: 'candidate', access_scope: 'private', identity_principal_id: 41)

    expect(scope.reinforce(boost: 0.2, count_access: true, updated_at: started)).to eq(1)
    expect(scope.reinforce(boost: 0.2, count_access: true, updated_at: started + 1)).to eq(1)

    expect(stale).to include(confidence: 0.5, access_count: 0)
    expect(entries.where(id: id).naked.first).to include(confidence: be_within(0.0001).of(0.9), access_count: 2, updated_at: started + 1)
    expect(entries.where(id: other).naked.first).to include(confidence: 0.5, access_count: 0)
  end

  it 'caps confidence and protects confidence and access count from supplied attributes' do
    id = entry(confidence: 0.95, access_count: 4)
    attributes = { confidence: -10, access_count: 500, embedding_space_id: 'a' * 64, embedding_dimensions: 1024 }.freeze

    expect(entries.where(id: id).reinforce(boost: 0.2, updated_at: started, **attributes)).to eq(1)

    expect(entries.where(id: id).naked.first).to include(confidence: 1.0, access_count: 4, embedding_space_id: 'a' * 64,
                                                         embedding_dimensions: 1024, updated_at: started)
    expect(attributes).to include(confidence: -10, access_count: 500)
  end

  it 'writes native embedding storage alongside reinforcement' do
    id = entry
    embedding = Legion::JSON.dump(Array.new(1024, 0.125))
    provenance = Legion::JSON.dump({ provider: 'fixture', model: 'embedding' })

    entries.where(id: id).reinforce(boost: 0.1, count_access: true, updated_at: started,
                                    embedding: embedding, embedding_provenance: provenance)

    row = entries.where(id: id).naked.first
    expect(Legion::JSON.load(row[:embedding])).to eq(Array.new(1024, 0.125))
    expect(Legion::JSON.load(row[:embedding_provenance])).to eq(provider: 'fixture', model: 'embedding')
  end

  it 'protects arithmetic and timestamp columns from string-key attributes' do
    id = entry(confidence: 0.8, access_count: 4)
    attributes = { 'confidence' => -10, 'access_count' => 500, 'updated_at' => started - 1 }.freeze

    entries.where(id: id).reinforce(boost: 0.1, updated_at: started, **attributes)

    expect(entries.where(id: id).naked.first).to include(confidence: be_within(0.0001).of(0.9), access_count: 4, updated_at: started)
  end

  it 'returns zero when the selected entry no longer satisfies the receiver predicates' do
    id = entry
    scope = entries.where(id: id, status: 'candidate')
    entries.where(id: id).update(status: 'archived')

    expect(scope.reinforce(boost: 0.2, count_access: true, updated_at: started)).to eq(0)
    expect(entries.where(id: id).naked.first).to include(confidence: 0.5, access_count: 0)
  end

  it 'preserves null confidence and caps an already fully reinforced entry' do
    unknown = entry(confidence: nil)
    full = entry(confidence: 1.0)

    entries.where(id: unknown).reinforce(boost: 0.2, count_access: true, updated_at: started)
    entries.where(id: full).reinforce(boost: 0.2, count_access: true, updated_at: started)

    expect(entries.where(id: unknown).naked.first).to include(confidence: nil, access_count: 1)
    expect(entries.where(id: full).naked.first).to include(confidence: 1.0, access_count: 1)
  end

  it 'updates only selected fields while refreshing unchanged and null activity rows' do
    changed = skill
    unchanged = skill(last_active_at: nil)
    future = skill(last_active_at: started + 1)
    equal = skill(last_active_at: started)
    rows = [{ id: changed[:id], entry_count: 7 }.freeze, { id: unchanged[:id] }.freeze,
            { id: future[:id], entry_count: 100, proficiency: 0.9 }.freeze,
            { id: equal[:id], proficiency: 0.8 }.freeze].freeze

    expect(expertise.update_batch(rows: rows, started: started, at: started + 2)).to eq(3)

    expect(expertise.where(id: changed[:id]).naked.first).to include(entry_count: 7, proficiency: 0.4, last_active_at: started + 2)
    expect(expertise.where(id: unchanged[:id]).naked.first).to include(entry_count: 2, proficiency: 0.4, last_active_at: started + 2)
    expect(expertise.where(id: future[:id]).naked.first).to include(entry_count: 2, proficiency: 0.4, last_active_at: started + 1)
    expect(expertise.where(id: equal[:id]).naked.first).to include(entry_count: 2, proficiency: 0.8, last_active_at: started + 2)
  end

  it 'preserves ingestion written after the caller selected a batch' do
    original = skill
    rows = [{ id: original[:id], entry_count: 3, proficiency: 0.5 }]
    expertise.where(id: original[:id]).update(entry_count: 9, proficiency: 0.9, last_active_at: started + 1)

    expect(expertise.update_batch(rows: rows, started: started, at: started)).to eq(0)
    expect(expertise.where(id: original[:id]).naked.first).to include(entry_count: 9, proficiency: 0.9, last_active_at: started + 1)
  end

  it 'keeps historical duplicate pairs and updates only the selected row' do
    first = skill(agent_id: 'duplicate')
    second = skill(agent_id: 'duplicate')
    selected = expertise.where(agent_id: 'duplicate', domain: 'ruby').order(:id).naked.first
    untouched = [first, second].find { |row| row[:id] != selected[:id] }

    expect(expertise.update_batch(rows: [{ id: selected[:id], entry_count: 5 }], started: started, at: started)).to eq(1)
    expect(expertise.where(id: untouched[:id]).naked.first).to eq(untouched)
    expect(expertise.where(agent_id: 'duplicate', domain: 'ruby').count).to eq(2)
  end

  it 'preserves additional expertise receiver predicates' do
    selected = skill(agent_id: 'selected')
    excluded = skill(agent_id: 'excluded')
    rows = [selected, excluded].map { |row| { id: row[:id], entry_count: 8 } }

    expect(expertise.where(agent_id: 'selected').update_batch(rows: rows, started: started, at: started)).to eq(1)
    expect(expertise.where(id: excluded[:id]).naked.first).to eq(excluded)
  end

  it 'inserts absent pairs while leaving existing duplicate pairs untouched' do
    first = skill(agent_id: 'arrived')
    second = skill(agent_id: 'arrived')
    rows = [{ agent_id: 'arrived', domain: 'ruby', entry_count: 10, proficiency: 0.9 }.freeze,
            { agent_id: 'missing', domain: 'ruby', entry_count: 3, proficiency: 0.6 }.freeze,
            { agent_id: 'missing', domain: 'sql', entry_count: 4, proficiency: 0.7 }.freeze].freeze

    expect(expertise.insert_missing(rows: rows, at: started)).to be_nil

    expect(expertise.where(agent_id: 'arrived').naked.all).to match_array([first, second])
    expect(expertise.where(agent_id: 'missing').naked.all).to contain_exactly(
      include(domain: 'ruby', entry_count: 3, proficiency: 0.6, last_active_at: started),
      include(domain: 'sql', entry_count: 4, proficiency: 0.7, last_active_at: started)
    )
    expect { expertise.insert_missing(rows: rows, at: started + 1) }.not_to(change { expertise.count })
  end

  it 'does not write empty expertise batches' do
    expect(expertise.update_batch(rows: [], started: started, at: started)).to eq(0)
    expect(expertise.insert_missing(rows: [], at: started)).to be_nil
  end

  it 'uses one statement per nonempty operation and no statements for empty batches' do
    logger = nil
    id = entry
    existing = skill
    sql = StringIO.new
    logger = Logger.new(sql)
    Legion::Data.connection.loggers << logger

    entries.where(id: id).reinforce(boost: 0.1, updated_at: started)
    expertise.update_batch(rows: [{ id: existing[:id], entry_count: 5 }], started: started, at: started)
    expertise.insert_missing(rows: [{ agent_id: 'bounded', domain: 'ruby', entry_count: 3, proficiency: 0.5 }], at: started)

    expect(sql.string.scan(/\bUPDATE\b/).size).to eq(2)
    expect(sql.string.scan(/\bINSERT\b/).size).to eq(1)
    sql.truncate(0)
    sql.rewind

    expertise.update_batch(rows: [], started: started, at: started)
    expertise.insert_missing(rows: [], at: started)

    expect(sql.string).to be_empty
  ensure
    Legion::Data.connection.loggers.delete(logger) if logger
  end
end
