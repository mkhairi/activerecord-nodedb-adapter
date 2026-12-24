module NodeDB
  # Include in an ActiveRecord model whose collection has a SPARSEVECTOR column.
  #
  #   class Doc < ApplicationRecord
  #     include NodeDB::SparseVector
  #     sparse_vector_column :terms
  #   end
  #
  #   Doc.create!(terms: {3 => 1.0, 7 => 0.5})
  #   Doc.where(topic: "db").nearest_sparse(:terms, {3 => 1.0}, limit: 10)
  module SparseVector
    extend ActiveSupport::Concern
    include SearchScore

    included do
      class_attribute :_sparse_vector_columns, default: []
    end

    class_methods do
      # Declares the attribute, so it reads and writes a Hash.
      def sparse_vector_column(name)
        attribute name, ActiveRecord::ConnectionAdapters::Nodedb::Type::SparseVector.new
        self._sparse_vector_columns |= [name.to_sym]
      end

      # Returns a relation of the records that share a dimension with `query`,
      # best match first. `search_score` is the dot product. The search applies
      # the scope it is called on.
      def nearest_sparse(column, query, limit:)
        relation = RowScope.check_ranked(all, "nearest_sparse")
        column = SearchScore.column!(column, _sparse_vector_columns, "sparse_vector_column", "column")
        limit = SearchScore.limit!(limit)
        type = type_for_attribute(column)
        literal = type.serialize(query)
        if type.deserialize(literal).to_h.values.all?(&:zero?)
          raise ArgumentError, "the sparse query has no weight that is not zero"
        end
        check_sparse_storage(column)

        # With the table name in front of the column, NodeDB returns no rows.
        score = with_connection do |conn|
          "sparse_score(#{conn.quote_column_name(column)}, #{conn.quote(literal)})"
        end
        SearchScore.rank(relation, score, limit: limit)
      end

      private

      # NodeDB has a sparse index only for a SPARSEVECTOR column of a
      # document_strict collection. On any other, a search returns no rows and
      # no error.
      def check_sparse_storage(column)
        return if @sparse_storage_checked == [table_name, column]

        storage = with_connection { |conn| conn.send(:collection_storage, table_name) }
        unless storage == "document_strict" && columns_hash[column.to_s]&.sql_type&.match?(/\ASPARSEVECTOR\b/i)
          raise ArgumentError, "nearest_sparse needs a SPARSEVECTOR column on a document_strict collection. " \
            "NodeDB does not report #{table_name}.#{column} as one"
        end
        @sparse_storage_checked = [table_name, column]
      end
    end
  end
end
