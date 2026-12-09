require "json"

module ActiveRecord
  module ConnectionAdapters
    module Nodedb
      module Type
        # Cast for NodeDB VECTOR(N) columns.
        #
        # NodeDB renders a vector as `{0.1,0.2}` on a strict collection and
        # `[0.1,0.2]` on a schemaless one. Builds before fb077ae98 also sent
        # `["0.1","0.2"]` (BUG-073), which stays accepted. We accept Ruby arrays of numerics on assignment and serialise them into
        # the literal NodeDB's INSERT path expects.
        class Vector < ActiveModel::Type::Value
          # A serialized vector. The vector engine accepts only an array, so
          # the adapter writes this as `ARRAY[...]` inline and as a `float8[]`
          # parameter. `to_s` returns the `[0.1, 0.2]` text that a native bind
          # sends. Rails reloads a saved attribute from this value, so `cast`
          # takes it too.
          Data = ::Data.define(:values) do
            def to_s = "[" + values.join(", ") + "]"
          end

          attr_reader :dim

          def initialize(sql_type: nil, dim: nil)
            super()
            @dim = dim || extract_dim(sql_type)
          end

          def type = :vector
          def serializable?(value) = value.nil? || value.is_a?(Array) || value.is_a?(String)

          def cast(value)
            case value
            when nil then nil
            when Array then value.map(&:to_f)
            when Data then value.values
            when String then begin
              JSON.parse(value.tr("{}", "[]")).map(&:to_f)
            rescue
              nil
            end
            end
          end

          def serialize(value)
            return nil if value.nil?
            arr = cast(value) or return nil
            Data.new(arr)
          end

          private

          def extract_dim(sql_type)
            return nil unless sql_type
            sql_type.to_s.match(/\((\d+)\)/)&.[](1)&.to_i
          end
        end
      end
    end
  end
end
