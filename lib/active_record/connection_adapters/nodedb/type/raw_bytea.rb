module ActiveRecord
  module ConnectionAdapters
    module Nodedb
      module Type
        # BYTEA over the native transport. The value arrives as raw bytes, so
        # PostgreSQL's unescape_bytea would corrupt any that hold a backslash.
        class RawBytea < ActiveModel::Type::Binary
          def deserialize(value)
            return if value.nil?

            value.is_a?(Data) ? value.to_s : value.b
          end
        end
      end
    end
  end
end
