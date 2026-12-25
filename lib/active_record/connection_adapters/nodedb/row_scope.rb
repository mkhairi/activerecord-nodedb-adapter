module NodeDB
  # The concern helpers that read or delete rows start from the scope they are
  # called on. A limit, a join or a group changes meaning inside such a helper,
  # and dropping it can return rows outside the scope. So those raise.
  module RowScope # :nodoc:
    # Returns `relation` with its conditions in parentheses, or raises
    # ArgumentError. `where`, `none`, `default_scope`, STI and an order pass. A
    # select passes too, because it does not change which rows match.
    # `select_all` replaces it. `as_of` applies it.
    def self.check(relation, helper, limit_argument: false)
      clause = unsupported_clause(relation)
      return group_conditions(relation) unless clause

      fix = if limit_argument && clause == "limit"
        "Use the limit: argument of #{helper}"
      else
        "Remove it from the scope"
      end
      raise ArgumentError, "#{helper} cannot apply the #{clause} of the scope. #{fix}"
    end

    # The check for a search that returns a relation. The search orders the rows
    # itself, so an order in the scope raises too.
    #
    # The caller can add conditions to the relation, so each condition gets its
    # parentheses when Rails builds the SQL. See GroupedConditions.
    def self.check_ranked(relation, helper)
      raise ArgumentError, "#{helper} cannot apply the order of the scope. Remove it from the scope" if relation.order_values.any?

      check(relation, helper, limit_argument: true) # Only for its errors.
      relation.extending(GroupedConditions)
    end

    # Rails puts no parentheses around `where(Arel.sql("a = ? OR b = ?", 1, 2))`.
    # Without them, a condition that a helper adds binds to the last branch
    # only, and rows outside it match.
    def self.group_conditions(relation)
      return relation if relation.where_clause.empty?

      relation.unscope(:where).where(Arel::Nodes::Grouping.new(relation.where_clause.ast))
    end
    private_class_method :group_conditions

    # Reads `columns`, an SQL select list, from `relation`.
    #
    # The values go out as SQL literals. With bound values, a vector search over
    # pgwire returns no `_surrogate` on a document_strict collection.
    # The select list is a node, because Rails loads the schema for a String.
    # DESCRIBE does not find a collection with upper-case letters in its name.
    def self.select_all(relation, columns)
      relation = relation.unscope(:select).select(Arel::Nodes::Fragments.new([Arel.sql(columns)]))
      relation.model.with_connection do |conn|
        conn.unprepared_statement { conn.select_all(relation) }
      end
    end

    # Adds `column = value`. The value is quoted as it is, without a cast, so
    # this needs no schema. An Array raises, so one call matches one key.
    def self.where_key(relation, column, value)
      relation.where(relation.arel_table[column].eq(Arel::Nodes::Quoted.new(value)))
    end

    def self.unsupported_clause(relation)
      if relation.limit_value then "limit"
      elsif relation.offset_value then "offset"
      elsif relation.joins_values.any? || relation.left_outer_joins_values.any? then "join"
      elsif relation.eager_loading? then "includes with references"
      elsif relation.group_values.any? then "group"
      elsif !relation.having_clause.empty? then "having"
      elsif relation.distinct_value then "distinct"
      elsif !relation.from_clause.empty? then "custom from"
      elsif relation.lock_value then "lock"
      elsif relation.with_values.any? then "CTE"
      end
    end
    private_class_method :unsupported_clause

    # Rails builds `WHERE tenant = 1 AND a = 2 OR b = 3` from a condition such
    # as `Arel.sql("a = ? OR b = ?", 2, 3)`, and the last branch returns rows
    # outside the scope. `where` and `merge` both add conditions, so this groups
    # them where Rails reads them. An equality needs no parentheses, and Rails
    # looks for it by class.
    module GroupedConditions # :nodoc:
      def where_clause
        clause = super
        return clause if clause.empty?

        ast = clause.ast
        conditions = ast.is_a?(Arel::Nodes::And) ? ast.children : [ast]
        ActiveRecord::Relation::WhereClause.new(conditions.map { |node|
          (node.equality? || node.is_a?(Arel::Nodes::Grouping)) ? node : Arel::Nodes::Grouping.new(node)
        })
      end
    end
  end
end
