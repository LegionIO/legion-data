# frozen_string_literal: true

require 'legion/data/models/llm/model_helpers'

module Legion
  module Data
    module Models
      module LLM
        class SkillEvent < Sequel::Model(:llm_skill_events)
          include Legion::Data::Models::LLM::ModelHelpers

          many_to_one :conversation
        end
      end
    end
  end
end
