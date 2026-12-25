require "json"

module ActiveRecord
  module ConnectionAdapters
    module Nodedb
      module Type
        # Cast for NodeDB VECTOR(N) columns.
        #
        # NodeDB renders a vector as `{0.1,0.2}` on a strict collection and
        # `[0.1,0.2]` on a schemaless one. We accept Ruby arrays of numerics on
        # assignment and serialise them into the literal NodeDB's INSERT path
        # expects.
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

          # User input. A value that is not a vector raises ArgumentError.
          def cast(value)
            case value
            when nil then nil
            when Data then value.values.dup
            when Array then finite_floats(value)
            when String then (value.valid_encoding? && value.strip.empty?) ? nil : finite_floats(parse(value))
            else raise ArgumentError, "cannot cast #{value.class} to a vector"
            end
          end

          # Raise at assignment, not at the first read or save.
          def assert_valid_value(value) = cast(value)

          # Stored value. A schemaless field can hold anything, so a read
          # returns nil for a value that is not a vector. pgwire sends text.
          # The native transport sends decoded Ruby objects.
          def deserialize(value)
            case value
            when Data then value.values.dup
            when String then JSON.parse(value.tr("{}", "[]")).map(&:to_f)
            when Array then value.map(&:to_f)
            end
          rescue JSON::ParserError, NoMethodError, ArgumentError, EncodingError
            nil
          end

          # NodeDB's text of a number differs from Ruby's, so compare the
          # numbers, not the text.
          def changed_in_place?(raw_old_value, new_value)
            deserialize(raw_old_value) != new_value
          end

          def serialize(value)
            return nil if value.nil?
            arr = cast(value) or return nil
            Data.new(arr)
          end

          private

          def parse(text)
            parsed = JSON.parse(text.tr("{}", "[]"))
            return parsed if parsed.is_a?(Array)

            raise ArgumentError, "#{text.inspect.truncate(80)} is not a vector"
          rescue JSON::ParserError, EncodingError
            raise ArgumentError, "#{text.inspect.truncate(80)} is not a vector"
          end

          def finite_floats(values)
            values.map do |v|
              float = Float(v, exception: false)
              next float if float&.finite?

              raise ArgumentError, "vector element #{v.inspect} is not a finite number"
            end
          end

          def extract_dim(sql_type)
            return nil unless sql_type
            sql_type.to_s.match(/\((\d+)\)/)&.[](1)&.to_i
          end
        end
      end
    end
  end
end
