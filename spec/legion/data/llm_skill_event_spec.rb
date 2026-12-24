# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Data::Models::LLM::SkillEvent do
  it 'links events through the conversation and preserves the recorded identity and duration' do
    Legion::Data.connection.transaction(rollback: :always) do
      thread = Legion::Data::Models::LLM::Conversation.create
      now = Time.local(2026, 1, 1)
      attrs = { skill_name: 'summarize', duration_ms: 8, conversation_id: thread.id, recorded_at: now }.freeze
      skill = described_class.create(attrs)
      expect(skill.uuid).not_to be_empty
      expect(skill.refresh.values).to include(attrs)
      expect(skill.conversation).to eq(thread)
      expect(thread.skill_events).to eq([skill])

      event = attrs.merge(uuid: 'fixed-event').freeze
      id = described_class.insert(event)
      expect(described_class[id].values).to include(event)
      expect(described_class.insert(uuid: 'keyword-event', recorded_at: now, skill_name: 'inspect')).to be_a(Integer)
      expect { Legion::Data.connection.transaction(savepoint: true) { described_class.insert(event) } }
        .to raise_error(Sequel::UniqueConstraintViolation)
    end
  end
end
