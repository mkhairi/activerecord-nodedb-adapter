require_relative "search_score"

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
  # Returns a relation of records, best match first. `search_score` is the BM25
  # score. The search applies the scope it is called on:
  #
  #   Post.where(tenant_id: 1).fts_search("machine learning")
  module FullTextSearch
    extend ActiveSupport::Concern
    include SearchScore

    included do
      class_attribute :_fts_columns, default: {}
    end

    class_methods do
      def fts_column(name, language: "english")
        self._fts_columns = _fts_columns.merge(name.to_sym => {language: language})
      end

      # `column:` defaults to the first declared column. `fuzzy: true` also
      # matches a misspelled term.
      def fts_search(query, column: nil, limit: 20, fuzzy: false)
        relation = NodeDB::RowScope.check_ranked(all, "fts_search")
        column = _fts_columns.keys.first if column.nil?
        column = NodeDB::SearchScore.column!(column, _fts_columns.keys, "fts_column", "column:")
        limit = NodeDB::SearchScore.limit!(limit)
        # Both functions need the option. Without it, a fuzzy match scores 0.
        args = with_connection do |conn|
          "#{conn.quote_column_name(column)}, #{conn.quote(query)}#{", fuzzy => true" if fuzzy}"
        end
        NodeDB::SearchScore.rank(relation.where(Arel.sql("text_match(#{args})")), "bm25_score(#{args})", limit: limit)
      end
    end
  end
end
