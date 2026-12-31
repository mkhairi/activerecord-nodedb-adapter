require_relative "search_score"

module NodeDB
  # Include in an ActiveRecord model whose collection has a vector index.
  #
  #   class Article < ApplicationRecord
  #     include NodeDB::Vector
  #     vector_column :embedding, dim: 384
  #   end
  #
  #   Article.search_vector(:embedding, my_embedding, limit: 10)
  #   Article.nearest_vector(:embedding, my_embedding, limit: 10)  # records
  module Vector
    extend ActiveSupport::Concern
    include SearchScore

    included do
      class_attribute :_vector_columns, default: {}
    end

    # The IS NOT NULL of `nearest_vector`. Its own class tells it from a
    # condition of the caller.
    HasVector = Class.new(Arel::Nodes::NotEqual)
    private_constant :HasVector

    # `unscope(:where)`, `except` and `only` remove the condition, and then a
    # write reaches rows without a vector.
    module KeepsVector # :nodoc:
      def arel(aliases = nil)
        conditions = where_clause.ast
        conditions = conditions.is_a?(Arel::Nodes::And) ? conditions.children : [conditions]
        # The search puts each condition in parentheses.
        return super if conditions.any? { |node| (node.is_a?(Arel::Nodes::Grouping) ? node.expr : node).is_a?(HasVector) }

        raise ArgumentError, "nearest_vector needs its condition on the vector column. " \
          "Remove your own conditions with unscope(where: :column), or before the search"
      end
    end
    private_constant :KeepsVector

    class_methods do
      def vector_column(name, dim:, metric: :cosine)
        self._vector_columns = _vector_columns.merge(name.to_sym => {dim: dim, metric: metric})
      end

      # Returns a relation of records, nearest first. `search_distance` is the
      # distance. The search applies the scope it is called on. `column` defaults
      # to the only declared column.
      def nearest_vector(column = nil, embedding, limit:) # standard:disable Style/OptionalArguments
        relation = NodeDB::RowScope.check_ranked(all, "nearest_vector")
        column = NodeDB::SearchScore.column!(column, _vector_columns.keys, "vector_column", "column")
        limit = NodeDB::SearchScore.limit!(limit)
        # This call checks the embedding.
        NodeDB::SQL::Vector.search(table: table_name, column: column, embedding: embedding, limit: limit)
        # NodeDB `38d9d9f91` and newer return the rows without a vector last.
        # With a filter by primary key only, `38d9d9f91` returns those rows even
        # when the key does not match, so delete_all removes them. `7c735b314`
        # does not. The vector engine has no such rows, and there NodeDB,
        # `7c735b314` included, can find nothing with this condition.
        unless nodedb_vector_engine?
          relation = relation.where(HasVector.new(relation.arel_table[column], nil)).extending(KeepsVector)
        end
        floats = Array(embedding).map { |v| Float(v) }.join(", ")

        distance = with_connection { |conn| "vector_distance(#{conn.quote_column_name(column)}, ARRAY[#{floats}])" }
        NodeDB::SearchScore.rank(relation, distance, limit: limit, direction: "ASC", as: NodeDB::SearchScore::DISTANCE)
      end

      # Returns an Array of Hashes with keys "id", "surrogate", "distance".
      # `id` is the document id. `surrogate` is NodeDB's `_surrogate` column,
      # and nil on `38d9d9f91` and newer, which do not return that column.
      # A row without a vector is left out. NodeDB `38d9d9f91` and newer return
      # it last, without a distance. `38d9d9f91` does so even when it does not
      # match a filter by primary key.
      # The column name goes out without quotes, and NodeDB folds it to lower
      # case. A column with upper-case letters in its name is not found.
      #
      # The search applies the conditions of the scope it is called on. The
      # distance replaces the order of the scope. A scope with conditions, or
      # a `filter:`, needs the SELECT that SEARCH rewrites into, because
      # SEARCH takes no WHERE clause.
      def search_vector(column, embedding, limit: 10, filter: nil)
        relation = NodeDB::RowScope.check(all, :search_vector, limit_argument: true)
        # The column goes into the SQL without quotes.
        unless /\A[A-Za-z_]\w*\z/.match?(column.to_s)
          raise ArgumentError, "column must be a plain column name, got #{column.inspect}"
        end
        limit = NodeDB::SearchScore.limit!(limit)
        # Also checks the embedding for the SELECT below.
        search = NodeDB::SQL::Vector.search(
          table: quoted_table_name,
          column: column.to_s,
          embedding: embedding,
          limit: limit
        )
        rows = if filter || !relation.where_clause.empty?
          distance = "vector_distance(#{column}, ARRAY[#{Array(embedding).map { |v| Float(v) }.join(", ")}])"
          # The parentheses turn a filter that ends in a `--` comment, or an
          # empty one, into a parse error. Without them the comment drops
          # ORDER BY and LIMIT.
          relation = relation.where(Arel.sql("(#{filter})")) if filter
          NodeDB::RowScope.select_all(
            relation.reorder(Arel.sql(distance)).limit(limit), "*, #{distance} AS distance"
          )
        else
          with_connection { |conn| conn.select_all(search) }
        end
        # NodeDB folds the unquoted name. A result where no row has a vector can
        # lack the column, so the distance counts too. Builds that send
        # `_surrogate` also give no distance to a filtered search on the vector
        # engine, where each row has a vector, so there it does not count.
        vector = column.to_s.downcase
        rows.filter_map do |row|
          next if row.key?(vector) && row[vector].nil?
          next if row.key?("distance") && !row.key?("_surrogate") && [nil, "NaN"].include?(row["distance"]&.to_s)

          {
            "id" => row["id"],
            "surrogate" => row["_surrogate"] && Integer(row["_surrogate"]),
            "distance" => row["distance"]&.to_f
          }
        end
      end
    end
  end
end
