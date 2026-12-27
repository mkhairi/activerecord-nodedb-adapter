module ActiveRecord
  module ConnectionAdapters
    module Nodedb
      # NodeDB returns NULL in the renamed columns of a join, without an error,
      # when a sort key is a column that the select list does not hold under its
      # own name (seen on `65122e5b6`). `eager_load` renames every column.
      # One sort key that is not a column prevents it, so such a query gets a
      # constant one. DISTINCT and GROUP BY are right without it.
      class ArelVisitor < Arel::Visitors::PostgreSQL # :nodoc:
        CONSTANT_KEY = Arel.sql("NULL").freeze

        private

        def visit_Arel_Nodes_SelectStatement(o, collector)
          core = o.cores.last
          if o.orders.any? && core.source.right.any? && core.groups.empty? && core.set_quantifier.nil?
            o = o.dup
            o.orders += [CONSTANT_KEY]
          end
          super
        end
      end
    end
  end
end
