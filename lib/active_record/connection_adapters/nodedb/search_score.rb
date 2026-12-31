module NodeDB
  # Ranked searches that return a relation: `nearest_sparse`, `hybrid_search`,
  # `fts_search` and `nearest_vector`. Their concerns include this module.
  module SearchScore # :nodoc:
    # The name of the score in the result row. It is not `search_score`, so a
    # model can have a column of that name.
    COLUMN = "nodedb_search_score".freeze
    # The same for the distance of `nearest_vector`.
    DISTANCE = "nodedb_search_distance".freeze
    # The ORDER BY term of a ranked search.
    Term = Class.new(Arel::Nodes::SqlLiteral)

    # The score of a record that a ranked search returned, as a Float. A model
    # with its own `search_score` attribute keeps it, and the score of a search
    # is then in `record[:nodedb_search_score]`.
    def search_score
      search_result("search_score", COLUMN, "score", "fts_search, nearest_sparse or hybrid_search")
    end

    # The distance of a record that `nearest_vector` returned, as a Float. It is
    # nil where NodeDB reports none, or NaN. A model with its own `search_distance`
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

      # NodeDB `38d9d9f91` sends NaN for a NULL vector. As text, `to_f` makes 0.0 of it.
      value = self[column]
      value.to_f unless value.nil? || value.to_s == "NaN"
    end

    # Returns `relation` ordered by `score`, an SQL expression, best first. A
    # distance is best when it is small, so it takes `direction: "ASC"`.
    #
    # NodeDB cannot compute a score next to `*`, so the select list names each
    # column. ORDER BY repeats the expression, because `pluck` and `count`
    # replace the select list.
    def self.rank(relation, score, limit:, direction: "DESC", as: COLUMN)
      relation = relation.select(*columns(relation)) if relation.select_values.empty?
      relation.select(Arel.sql(score).as(as)).order(Term.new("#{score} #{direction}")).limit(limit).extending(Ranking)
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
      # Rails drops ORDER BY from `count` and `exists?`, which counts rows that
      # share no dimension with a sparse query. They read the ranked keys. With
      # DISTINCT, `count` loads the records.
      def count(column_name = nil)
        return super if block_given?
        if [nil, :all, "*"].include?(column_name)
          return ids.then(&:size) unless distinct_rows?

          # The keys say nothing about equal rows, so count the loaded records.
          # `clone` on an association resets its target. `spawn` copies its scope.
          size = (loaded? ? self : spawn).load.size
          return @async ? ActiveRecord::Promise::Complete.new(size) : size
        end

        if column_name.to_s.match?(/\A\s*DISTINCT\b/i)
          raise ArgumentError, "a ranked search cannot count distinct values. Use pluck(...).uniq.size"
        end

        pluck(column_name).then { |values| values.compact.size }
      end

      # An aggregate drops ORDER BY and reads rows outside the ranking. `sum`
      # with a block adds up the records, and does not come here.
      def calculate(operation, column_name)
        return count(column_name) if operation.to_s == "count"

        raise ArgumentError, "a ranked search cannot compute #{operation} in SQL, because NodeDB reads rows " \
          "outside the ranking. Use pluck and compute it in Ruby"
      end

      # Builds before `65122e5b6`, released 0.7.2 included, ignore DISTINCT here,
      # so the values keep their duplicates.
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

      # Rails asks for LIMIT 1, which can put another row first.
      def pick(*column_names) = pluck(*column_names).then(&:first)

      def offset!(_value)
        raise ArgumentError, "a ranked search cannot apply an offset, because NodeDB ranks only LIMIT rows. " \
          "Use a larger limit: and leave out the first records"
      end

      # find_each and in_batches call this too.
      def reorder!(*)
        raise ArgumentError, "a ranked search cannot change its order or run in batches. Sort the records, or use ids"
      end

      # Rails builds every statement of the relation here: a load, ids,
      # update_all, delete_all and a subquery. Without the ranking as the first
      # order, the statement reads or writes other rows. `only`, `except`,
      # `unscope` and a merge into an ordered relation come here.
      def arel(aliases = nil)
        offset!(offset_value) if offset_value
        reorder! unless order_values.first.is_a?(Term)
        super
      end

      # `dup` copies no singleton module, so the copy has none of these checks.
      def dup = clone

      # `ids` on an eager_load groups by the primary key, to drop the rows that a
      # join repeats.
      def group!(*args)
        return super if args == Array(primary_key)

        raise ArgumentError, "a ranked search cannot group. Group the records in Ruby, or start from " \
          "where(id: search.ids)"
      end

      private

      def distinct_rows?
        distinct_value || select_values.grep(String).any? { |value| value.match?(/\A\s*DISTINCT\b/i) }
      end

      # Builds before `65122e5b6`, released 0.7.2 included, ignore DISTINCT in a
      # ranked search of one collection. Newer builds raise. Rows are equal only
      # when the select list leaves out the primary key. DISTINCT allows no equal
      # rows, so equal rows mean a wrong result.
      def exec_queries(&block)
        super.tap do |loaded|
          next unless distinct_rows?

          rows = loaded.select(&:persisted?).map(&:attributes_before_type_cast)
          next if rows.uniq.size == rows.size

          # load_async marks the relation as loaded before this runs.
          reset
          raise ArgumentError, "a ranked search cannot load these distinct records, because NodeDB returns duplicates. " \
            "Remove distinct, and call uniq on the values in Ruby"
        end
      end

      # `first`, `second` and `take` load the relation. Rails gives them their
      # own LIMIT and OFFSET, and NodeDB scores a row by the LIMIT best ones.
      def find_nth_with_limit(...) = load && super
      def find_take = load && super
      def find_take_with_limit(...) = load && super

      # Rails drops the order to compute this in SQL. A record without the
      # timestamp attribute, as after select(:id), gives no timestamp, so the
      # column is then read with the order and the limit of the search. A NULL
      # is skipped, as MAX does in SQL. Rails before 8.1.4 raises for it on
      # loaded records. An eager_load is loaded first, because a condition can
      # name the joined table.
      def compute_cache_version(timestamp_column)
        load if eager_loading?
        column = timestamp_column.to_s
        stamps = if loaded? && records.all? { |record| record.has_attribute?(column) }
          records.map { |record| record.read_attribute(column) }
        else
          except(:eager_load, :includes, :preload, :distinct).pluck(column)
        end
        newest = stamps.compact.max
        newest ? "#{stamps.size}-#{newest.utc.to_fs(model.cache_timestamp_format)}" : stamps.size.to_s
      end
    end

    # A preload runs one statement for all owners, so the LIMIT of a ranked
    # scope counts the rows of all of them, and an owner gets too few rows.
    # One key is right.
    module RefuseRankedPreload # :nodoc:
      def load_records_for_keys(keys, &block)
        if keys.size > 1 && scope.is_a?(Ranking) && scope.limit_value
          raise ArgumentError, "a ranked search in an association scope cannot preload #{keys.size} keys, " \
            "because its limit: counts the rows of all owners. Read the association of each owner"
        end

        super
      end
    end
    ActiveRecord::Associations::Preloader::Association::LoaderQuery.prepend(RefuseRankedPreload)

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
