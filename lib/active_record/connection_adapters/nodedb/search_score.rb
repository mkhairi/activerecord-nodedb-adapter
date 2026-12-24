module NodeDB
  # Ranked searches that return a relation: `nearest_sparse` and
  # `hybrid_search`. Both concerns include this module.
  module SearchScore # :nodoc:
    # The name of the score in the result row. It is not `search_score`, so a
    # model can have a column of that name.
    COLUMN = "nodedb_search_score".freeze

    # The score of a record that a ranked search returned, as a Float. A model
    # with its own `search_score` attribute keeps it, and the score of a search
    # is then in `record[:nodedb_search_score]`.
    def search_score
      if has_attribute?("search_score") || self.class.has_attribute?("search_score")
        return _read_attribute("search_score") { |name| raise ActiveModel::MissingAttributeError, "missing attribute '#{name}' for #{self.class}" }
      end
      unless has_attribute?(COLUMN)
        raise ActiveModel::MissingAttributeError, "this #{self.class} has no search score. Read it from nearest_sparse or hybrid_search"
      end

      self[COLUMN]&.to_f
    end

    # Returns `relation` ordered by `score`, an SQL expression, best first.
    #
    # NodeDB cannot compute a score next to `*`, so the select list names each
    # column. ORDER BY repeats the expression, because `pluck` and `count`
    # replace the select list.
    def self.rank(relation, score, limit:)
      relation = relation.select(*columns(relation)) if relation.select_values.empty?
      relation.select(Arel.sql(score).as(COLUMN)).order(Arel.sql("#{score} DESC")).limit(limit).extending(Ranking)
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
        return super if block_given? || ![nil, :all].include?(column_name)

        ids.size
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
      return name.to_sym if name && declared.include?(name.to_sym)
      raise ArgumentError, "#{name.inspect} is not declared with #{macro}" if name

      raise ArgumentError, "#{argument} is required, because the model declares #{declared.size} columns with #{macro}"
    end
  end
end
