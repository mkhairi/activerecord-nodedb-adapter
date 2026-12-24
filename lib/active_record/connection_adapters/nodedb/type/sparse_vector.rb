module ActiveRecord
  module ConnectionAdapters
    module Nodedb
      module Type
        # Cast for NodeDB SPARSEVECTOR columns.
        #
        # The Ruby value is a Hash of dimension to weight, sorted by dimension:
        # `{3 => 1.0, 7 => 0.5}`. NodeDB stores the text as it arrives, and it
        # leaves a row whose text it cannot parse out of the index without an
        # error. So a value that is not a sparse vector raises here.
        class SparseVector < ActiveModel::Type::Value
          include ActiveModel::Type::Helpers::Mutable

          MAX_DIMENSION = 2**32 - 1
          LITERAL = /\A\s*\{(.*)\}\s*\z/m
          PAIR = /\A\s*(\d+)\s*:\s*(\S+)\s*\z/

          def type = :sparse_vector
          def serializable?(value) = value.nil? || value.is_a?(Hash) || value.is_a?(String)

          # Raise at assignment, not at the first read or save.
          def assert_valid_value(value) = serialize(value)

          # The literal that NodeDB reads: `{3: 1.0, 7: 0.5}`.
          def serialize(value)
            weights = normalize(value) or return nil
            "{" + weights.map { |dimension, weight| "#{dimension}: #{weight}" }.join(", ") + "}"
          end

          # Stored value. A row written without this type can hold any text, so
          # a read returns nil for text that is not a sparse vector. For a
          # duplicate dimension the last weight wins, as it does in NodeDB.
          def deserialize(value)
            pairs(value).to_h { |dimension, weight| [dimension!(dimension), weight!(weight)] }.sort.to_h if value.is_a?(String)
          rescue ArgumentError, EncodingError
            nil
          end

          # NodeDB returns the text as it was written, so another client's
          # spacing or order of dimensions is not a change.
          def changed_in_place?(raw_old_value, new_value)
            deserialize(raw_old_value) != new_value
          end

          private

          def normalize(value)
            case value
            when nil then return
            when Hash then pairs = value
            when String
              return if value.valid_encoding? && value.strip.empty?
              pairs = pairs(value)
            else raise ArgumentError, "cannot cast #{value.class} to a sparse vector"
            end

            pairs.each_with_object({}) do |(dimension, weight), weights|
              dimension = dimension!(dimension)
              raise ArgumentError, "sparse vector dimension #{dimension} is there twice" if weights.key?(dimension)

              weights[dimension] = weight!(weight)
            end.sort.to_h
          end

          def pairs(text)
            body = text[LITERAL, 1] or raise ArgumentError, "#{text.inspect.truncate(80)} is not a sparse vector"
            return [] if body.strip.empty?

            body.split(",", -1).map do |pair|
              pair.match(PAIR)&.captures or raise ArgumentError, "#{text.inspect.truncate(80)} is not a sparse vector"
            end
          end

          def dimension!(value)
            dimension = value.to_s.match?(/\A\d+\z/) ? value.to_s.to_i : -1
            return dimension if dimension.between?(0, MAX_DIMENSION)

            raise ArgumentError, "sparse vector dimension #{value.inspect} is not an integer from 0 to #{MAX_DIMENSION}"
          end

          # NodeDB holds a weight as a 32-bit float. It rejects a query with a
          # larger one, and leaves a stored row with one out of the index.
          def weight!(value)
            weight = Float(value, exception: false)
            return weight if weight && [weight].pack("e").unpack1("e").finite?

            raise ArgumentError, "sparse vector weight #{value.inspect} is not a finite 32-bit number"
          end
        end
      end
    end
  end
end
