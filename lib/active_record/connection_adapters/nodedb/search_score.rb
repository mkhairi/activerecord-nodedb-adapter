module NodeDB
  # Ranked searches that return a relation: `nearest_sparse`, `hybrid_search`,
  # `fts_search` and `nearest_vector`. Their concerns include this module.
  module SearchScore # :nodoc:
    # The name of the score in the result row. It is not `search_score`, so a
    # model can have a column of that name.
    COLUMN = "nodedb_search_score".freeze
    # The same for the distance of `nearest_vector`.
    DISTANCE = "nodedb_search_distance".freeze

    # The score of a record that a ranked search returned, as a Float. A model
    # with its own `search_score` attribute keeps it, and the score of a search
    # is then in `record[:nodedb_search_score]`.
    def search_score
      search_result("search_score", COLUMN, "score", "fts_search, nearest_sparse or hybrid_search")
    end

    # The distance of a record that `nearest_vector` returned, as a Float. It is
    # nil where NodeDB reports none. A model with its own `search_distance`
    # attribute keeps it, as with `search_score`.
    def search_distance
      search_result("search_distance", DISTANCE, "distance", "nearest_vector")
    end

    private def search_result(attribute, column, noun, searches)
      if has_attribute?(attribute) || self.class.has_attribute?(attribute)
        return _read_attribute(attribute) { |name| raise ActiveModel::MissingAttributeError, "missing attribute '#{name}' for #{self.class}" }
      end
      unless has_attribute?(column)
        raise ActiveModel::MissingAttributeError, "this #{self.class} has no search #{noun}. Read it from #{searches}"
      end

      self[column]&.to_f
    end

    # Returns `relation` ordered by `score`, an SQL expression, best first. A
    # distance is best when it is small, so it takes `direction: "ASC"`.
    #
    # NodeDB cannot compute a score next to `*`, so the select list names each
    # column. ORDER BY repeats the expression, because `pluck` and `count`
    # replace the select list.
    def self.rank(relation, score, limit:, direction: "DESC", as: COLUMN)
      relation = relation.select(*columns(relation)) if relation.select_values.empty?
      relation.select(Arel.sql(score).as(as)).order(Arel.sql("#{score} #{direction}")).limit(limit).extending(Ranking)
    end

    def self.columns(relation)
      model = relation.model
      # A schemaless collection reports only `id`.
      names = model.nodedb_schemaless? ? model.attribute_names : model.column_names
      names.map { |name| relation.arel_table[name] }
    end
    private_class_method :columns

    # Rails counts, tests and pages a relation with a second query that leaves
    # out ORDER BY or changes LIMIT. The ranking decides which rows match, so
    # that query is about other rows than the relation returns.
    module Ranking # :nodoc:
      # `count` and `exists?` read the ranked keys. Rails drops ORDER BY there,
      # which counts rows that share no dimension with a sparse query.
      def count(column_name = nil)
        return super if block_given?
        return ids.size if [nil, :all, "*"].include?(column_name)

        pluck(column_name).compact.size
      end

      # An aggregate drops ORDER BY and reads rows outside the ranking. `sum`
      # with a block adds up the records, and does not come here.
      def calculate(operation, column_name)
        return count(column_name) if operation.to_s == "count"

        raise ArgumentError, "a ranked search cannot compute #{operation} in SQL, because NodeDB reads rows " \
          "outside the ranking. Use pluck and compute it in Ruby"
      end

      # DISTINCT without the score in the select list returns duplicates.
      def pluck(*column_names)
        if distinct_value
          raise ArgumentError, "a ranked search cannot pluck distinct values, because NodeDB returns duplicates. " \
            "Use pluck(...).uniq"
        end

        super
      end

      def exists?(conditions = :none)
        return super if !conditions || conditions.is_a?(ActiveRecord::Base)
        return ids.any? if conditions == :none

        conditions = {primary_key => conditions} unless conditions.is_a?(Array) || conditions.is_a?(Hash)
        where(conditions).exists?
      end

      # LIMIT 1 can put another row first. See find_nth_with_limit.
      def pick(...) = load && super

      def offset!(_value)
        raise ArgumentError, "a ranked search cannot apply an offset, because NodeDB ranks only LIMIT rows. " \
          "Use a larger limit: and leave out the first records"
      end

      # find_each and in_batches call this too.
      def reorder!(*)
        raise ArgumentError, "a ranked search cannot change its order or run in batches. Sort the records, or use ids"
      end

      # Without ORDER BY, LIMIT keeps any rows, and update_all writes to them.
      def unscope!(*args)
        reorder! if args.include?(:order)
        super
      end

      def except(*skips)
        reorder! if skips.include?(:order)
        super
      end

      # `ids` on an eager_load groups by the primary key, to drop the rows that a
      # join repeats.
      def group!(*args)
        return super if args == Array(primary_key)

        raise ArgumentError, "a ranked search cannot group. Group the records in Ruby, or start from " \
          "where(id: search.ids)"
      end

      private

      # `first`, `second` and `take` load the relation. Rails gives them their
      # own LIMIT and OFFSET, and NodeDB scores a row by the LIMIT best ones.
      def find_nth_with_limit(...) = load && super
      def find_take = load && super
      def find_take_with_limit(...) = load && super
    end

    def self.limit!(limit)
      return limit if limit.is_a?(Integer) && limit.positive?

      raise ArgumentError, "limit: must be a positive Integer, got #{limit.inspect}"
    end

    def self.column!(name, declared, macro, argument)
      return declared.first if name.nil? && declared.one?
      return name.to_s.to_sym if name && declared.include?(name.to_s.to_sym)
      raise ArgumentError, "#{name.inspect} is not declared with #{macro}" if name

      raise ArgumentError, "#{argument} is required, because the model declares #{declared.size} columns with #{macro}"
    end
  end
end
