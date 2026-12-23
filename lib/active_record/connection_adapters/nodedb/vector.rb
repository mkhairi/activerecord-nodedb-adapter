module NodeDB
  # Include in an ActiveRecord model whose collection has a vector index.
  #
  #   class Article < ApplicationRecord
  #     include NodeDB::Vector
  #     vector_column :embedding, dim: 384
  #   end
  #
  #   Article.search_vector(:embedding, my_embedding, limit: 10)
  module Vector
    extend ActiveSupport::Concern

    included do
      class_attribute :_vector_columns, default: {}
    end

    class_methods do
      def vector_column(name, dim:, metric: :cosine)
        self._vector_columns = _vector_columns.merge(name.to_sym => {dim: dim, metric: metric})
      end

      # Returns an Array of Hashes with keys "id", "surrogate", "distance".
      # NodeDB's SEARCH ... USING VECTOR() projects `id`, `_surrogate`,
      # and the computed `distance` as real result columns (identical over
      # pgwire and native). `id` is the document id on schemaless,
      # document_strict and vector-engine collections.
      # The column name goes out without quotes, and NodeDB folds it to lower
      # case. A column with upper-case letters in its name is not found.
      def search_vector(column, embedding, limit: 10, filter: nil)
        sql = NodeDB::SQL::Vector.search(
          table: quoted_table_name,
          column: column.to_s,
          embedding: embedding,
          limit: limit,
          filter: filter
        )
        with_connection { |conn| conn.select_all(sql) }.map do |row|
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
