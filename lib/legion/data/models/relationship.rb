# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Data
    module Model
      class Relationship < Sequel::Model
        include Legion::Logging::Helper

        many_to_one :trigger, class: 'Legion::Data::Model::Function'
        many_to_one :action, class: 'Legion::Data::Model::Function'
        many_to_one :chain
        one_to_many :tasks

        def self.task_targets(trigger_id:, **)
          join(:functions, id: :action_id)
            .join(:runners, id: Sequel[:functions][:runner_id])
            .join(:extensions, id: Sequel[:runners][:extension_id])
            .where(Sequel[:relationships][:trigger_id] => trigger_id,
                   Sequel[:relationships][:active] => true, Sequel[:functions][:active] => true,
                   Sequel[:functions][:remote_invocable] => true, Sequel[:runners][:active] => true,
                   Sequel[:extensions][:active] => true)
            .select_all(:relationships)
            .select_append(Sequel[:relationships][:id].as(:relationship_id), Sequel[:runners][:id].as(:runner_id),
                           Sequel[:runners][:queue], Sequel[:runners][:routing_key], Sequel[:runners][:namespace],
                           Sequel[:runners][:namespace].as(:runner_class), Sequel[:functions][:id].as(:function_id),
                           Sequel[:functions][:name].as(:function), Sequel[:extensions][:exchange])
            .order(Sequel[:relationships][:id]).naked.all
        end
      end
    end
  end
end
