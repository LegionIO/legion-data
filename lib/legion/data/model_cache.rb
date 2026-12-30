# frozen_string_literal: true

require 'date'
require 'digest'
require 'time'
require 'legion/logging/helper'

module Legion
  module Data
    # Persisted row representation at Sequel's cache-store boundary.
    class ModelCache
      include Legion::Logging::Helper

      FORMAT = 'legion-data-model-v1'

      def initialize(model:, store:, **)
        owners = [Legion::Data::Model::Relationship, Legion::Data::Model::Node, Legion::Data::Model::Setting]
        raise ArgumentError, 'unregistered model cache owner' unless owners.include?(model)

        @model = model
        @store = store
      end

      # Positional methods implement Sequel's documented store protocol.
      def get(key)
        payload = @store.get(storage_key(key))
        return if payload.nil?
        return miss unless payload.is_a?(Array) && payload.size == 5 && payload[0] == FORMAT &&
                           payload[1] == @model.name && payload[2] == key && payload[3] == schema &&
                           payload[4].is_a?(Array) && payload[4].size == @model.db_schema.size

        begin
          values = @model.db_schema.keys.zip(payload[4].map { |field| decode(field) }).to_h
        rescue ArgumentError, RangeError => e
          error = ArgumentError.new('Invalid model cache row encoding')
          error.set_backtrace(e.backtrace)
          handle_exception(error, level: :warn, operation: :model_cache_decode, model: @model.name)
          return
        end
        return miss unless valid_values?(values) && values[@model.primary_key] && @model.cache_key(values[@model.primary_key]) == key

        @model.load(values)
      end

      def set(key, record, ttl)
        return miss(false) unless record.is_a?(@model) && @model.cache_key(record.pk) == key &&
                                  record.values.keys.sort == @model.db_schema.keys.sort && valid_values?(record.values)

        fields = @model.db_schema.keys.map { |column| encode(record.values[column]) }
        return miss(false) if fields.any?(&:nil?)

        @store.set(storage_key(key), [FORMAT, @model.name, key, schema, fields], ttl: ttl, async: false)
      end

      def delete(key)
        @store.delete(storage_key(key), async: false)
      end

      private

      def schema
        @model.db_schema.map do |column, definition|
          [column.to_s, definition[:type].to_s, definition[:db_type].to_s, definition[:allow_null],
           (Sequel.datetime_class.name if definition[:type] == :datetime)]
        end
      end

      def valid_values?(values)
        @model.db_schema.all? do |column, definition|
          value = values[column]
          next definition[:allow_null] != false if value.nil?

          case definition[:type]
          when :integer then value.is_a?(Integer)
          when :boolean then [true, false].include?(value)
          when :string, :blob then value.is_a?(String) && value.valid_encoding?
          when :datetime then value.is_a?(Sequel.datetime_class)
          else false
          end
        end
      end

      def storage_key(key)
        database = @model.db
        identity = [database.database_type.to_s, *database.opts.values_at(:host, :port, :database, :user, :username, :search_path).map(&:to_s)]
        host = database.opts[:host].to_s.downcase
        if database.database_type == :sqlite || host.empty? || %w[localhost ::1 [::1]].include?(host) ||
           host.start_with?('/') || /\A127(?:\.\d{1,3}){3}\z/.match?(host)
          identity << Legion::Settings[:client][:hostname]
        end
        identity << [::Process.pid, database.object_id] if database.database_type == :sqlite && [nil, '', ':memory:'].include?(database.opts[:database])
        if database.database_type == :postgres && Legion::Data::Rls::RLS_TABLES.include?(@model.table_name)
          identity << database.get(Sequel.function(:current_setting, 'app.current_tenant', true))
        end
        "#{FORMAT}:#{Digest::SHA256.hexdigest(Legion::JSON.dump(identity))}:#{key}"
      end

      def miss(result = nil)
        log.warn("Data model cache entry rejected model=#{@model.name}")
        result
      end

      def encode(value)
        case value
        when nil then ['null']
        when Integer, true, false then ['scalar', value]
        when Sequel::SQL::Blob then ['blob', [value].pack('m0')]
        when String then ['string', value.encoding.name, [value].pack('m0')]
        when Time
          text = value.iso8601(9)
          parsed = Time.iso8601(text)
          ['time', text] if parsed == value && parsed.utc_offset == value.utc_offset
        when DateTime
          text = value.iso8601(9)
          parsed = DateTime.iso8601(text)
          ['datetime', text] if parsed == value && parsed.offset == value.offset && parsed.start == value.start
        end
      end

      def decode(field)
        raise ArgumentError, 'Invalid model cache field' unless field.is_a?(Array)

        case field[0]
        when 'null'
          raise ArgumentError, 'Invalid null field' unless field.size == 1

          nil
        when 'scalar'
          raise ArgumentError, 'Invalid scalar field' unless field.size == 2 && [Integer, TrueClass, FalseClass].any? { |type| field[1].is_a?(type) }

          field[1]
        when 'string'
          decode_string(field)
        when 'blob'
          raise ArgumentError, 'Invalid binary field' unless field.size == 2 && field[1].is_a?(String)

          Sequel.blob(field[1].unpack1('m0'))
        when 'time', 'datetime'
          decode_datetime(field)
        else
          raise ArgumentError, 'Unknown model cache field'
        end
      end

      def decode_string(field)
        raise ArgumentError, 'Invalid string field' unless field.size == 3 && field[1].is_a?(String) && field[2].is_a?(String)

        field[2].unpack1('m0').force_encoding(Encoding.find(field[1]))
      end

      def decode_datetime(field)
        raise ArgumentError, 'Invalid timestamp field' unless field.size == 2 && field[1].is_a?(String) && field[1].bytesize <= 64

        field[0] == 'time' ? Time.iso8601(field[1]) : DateTime.iso8601(field[1])
      end
    end
  end
end
