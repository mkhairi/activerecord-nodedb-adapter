module NodeDB
  # Include in a model backed by a NodeDB FTS-enabled collection.
  #
  #   class Post < ApplicationRecord
  #     include NodeDB::FullTextSearch
  #     fts_column :body, language: "english"
  #   end
  #
  #   Post.fts_search("machine learning", limit: 20)
  #   Post.fts_search("nural networks", fuzzy: true)
  #
  # Returns an Array of Hashes with key "id". NodeDB's text_match()
  # predicate filters rows server-side, so the previous bm25-score
  # null-drop workaround is gone. Look up the
  # full record via Model.where("id = ?", id).first if you need the body.
  #
  # The search applies the scope it is called on, and keeps its order:
  #
  #   Post.where(tenant_id: 1).fts_search("machine learning")
  module FullTextSearch
    extend ActiveSupport::Concern

    included do
      class_attribute :_fts_columns, default: {}
    end

    class_methods do
      def fts_column(name, language: "english")
        self._fts_columns = _fts_columns.merge(name.to_sym => {language: language})
      end

      def fts_search(query, column: _fts_columns.keys.first, limit: 20, fuzzy: false)
        relation = NodeDB::RowScope.check(all, :fts_search, limit_argument: true)
        # The column goes into the SQL without quotes.
        unless /\A[A-Za-z_]\w*\z/.match?(column.to_s)
          raise ArgumentError, "column: must be a plain column name, got #{column.inspect}"
        end
        limit = NodeDB::SearchScore.limit!(limit)
        quoted_q = with_connection { |conn| conn.quote(query) }
        fuzzy_opts = fuzzy ? ", fuzzy => true" : ""

        # text_match() filters server-side, so just project the id.
        hits = relation.where(Arel.sql("text_match(#{column}, #{quoted_q}#{fuzzy_opts})"))
          .limit(limit)

        NodeDB::RowScope.select_all(hits, "id").map { |row| {"id" => row["id"]} }
      end
    end
  end
end
