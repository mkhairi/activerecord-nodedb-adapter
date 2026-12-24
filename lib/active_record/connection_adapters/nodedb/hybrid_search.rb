module NodeDB
  # Include next to NodeDB::Vector and NodeDB::FullTextSearch to rank by both.
  #
  #   class Doc < ApplicationRecord
  #     include NodeDB::Vector
  #     include NodeDB::FullTextSearch
  #     include NodeDB::HybridSearch
  #     vector_column :embedding, dim: 384
  #     fts_column :body
  #   end
  #
  #   Doc.where(topic: "db").hybrid_search("raft quorum", embedding: vec, limit: 10)
  module HybridSearch
    extend ActiveSupport::Concern
    include SearchScore

    class_methods do
      # Returns a relation of records, best match first. NodeDB ranks the rows
      # by vector distance and by BM25 text score, and fuses the two ranks.
      # `search_score` is the fused score. The search applies the scope it is
      # called on.
      #
      # `text:` and `vector:` default to the only declared column. `k` holds the
      # two rank constants, vector first. A larger one gives that signal less
      # weight. NodeDB uses only their ratio.
      def hybrid_search(query, embedding:, limit:, text: nil, vector: nil, k: [60, 60])
        relation = RowScope.check_ranked(all, "hybrid_search")
        text = SearchScore.column!(text, try(:_fts_columns).to_h.keys, "fts_column", "text:")
        vector = SearchScore.column!(vector, try(:_vector_columns).to_h.keys, "vector_column", "vector:")
        limit = SearchScore.limit!(limit)
        raise ArgumentError, "the text query is empty" if query.to_s.strip.empty?
        unless k.is_a?(Array) && k.size == 2 && k.all? { |n| n.is_a?(Integer) && n.positive? }
          raise ArgumentError, "k: must be two positive Integers, got #{k.inspect}"
        end
        # This call checks the embedding.
        NodeDB::SQL::Vector.search(table: table_name, column: vector, embedding: embedding, limit: limit)
        floats = Array(embedding).map { |v| Float(v) }.join(", ")

        score = with_connection do |conn|
          "rrf_score(vector_distance(#{conn.quote_column_name(vector)}, ARRAY[#{floats}]), " \
            "bm25_score(#{conn.quote_column_name(text)}, #{conn.quote(query.to_s)}), #{k.join(", ")})"
        end
        SearchScore.rank(relation, score, limit: limit)
      end
    end
  end
end
