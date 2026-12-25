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
        floats = Array(embedding).map { |v| Float(v) }.join(", ")

        distance = with_connection { |conn| "vector_distance(#{conn.quote_column_name(column)}, ARRAY[#{floats}])" }
        NodeDB::SearchScore.rank(relation, distance, limit: limit, direction: "ASC", as: NodeDB::SearchScore::DISTANCE)
      end

      # Returns an Array of Hashes with keys "id", "surrogate", "distance".
      # NodeDB's SEARCH ... USING VECTOR() projects `id`, `_surrogate`,
      # and the computed `distance` as real result columns (identical over
      # pgwire and native). `id` is the document id on schemaless,
      # document_strict and vector-engine collections.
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
        rows.map do |row|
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
