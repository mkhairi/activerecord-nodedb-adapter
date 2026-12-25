# Full-Text Search Engine

NodeDB FTS provides BM25 ranking, 27-language support, CJK bigrams, and
fuzzy matching. There is no standalone `fts` engine — FTS lives on a `document_strict` collection
plus a `CREATE FULLTEXT INDEX`.

## Setup

```ruby
# Migration — create_fts builds the document_strict collection AND one
# fulltext index per listed column
create_fts :posts, fulltext: [:body, :title] do |t|
  t.text :id, primary_key: true
  t.text :title
  t.text :body
end

# Model
class Post < ApplicationRecord
  include NodeDB::FullTextSearch
  fts_column :body, language: "english"
  fts_column :title, language: "english"  # multiple FTS columns supported
end
```

## Queries

```ruby
hits = Post.fts_search("machine learning", limit: 20)
hits.map { |post| [post.id, post.title, post.search_score] }

Post.fts_search("deep learning", column: :title, limit: 5)
Post.fts_search("nural networks", fuzzy: true, limit: 10)   # typo-tolerant
```

`fts_search(query, column: nil, limit: 20, fuzzy: false)` returns a relation of
records, best match first. `search_score` is the BM25 score, a Float.

| Argument | Meaning |
|---|---|
| `column:` | A column that the model declares with `fts_column`. Default: the first declared one. Its letter case is exact. |
| `limit:` | A positive Integer. |
| `fuzzy:` | `true` also matches a misspelled term. |

A bad `column:` or `limit:` raises `ArgumentError`. A query that is not a String
can raise `TypeError` or an error from NodeDB. A Symbol, a Hash or an Array of
numbers raises nothing, and its quoted text is the query. An error from NodeDB,
such as for a column without a fulltext index, raises when the relation loads.

An empty relation means that no row in the scope matches the query. A blank
query matches no row.

A model with its own `search_score` attribute keeps it, and the score is then in
`post[:nodedb_search_score]`.

A schemaless collection reports only `id`. The search selects the attributes
that the model declares.

## Scopes and later calls

`fts_search` applies the scope it is called on: `where`, `none`, a
`default_scope` and the type of an STI subclass.

```ruby
Post.where(tenant_id: 1).fts_search("machine learning")
```

A scope with an order, a limit, an offset, a join, a group, `having`,
`distinct`, a custom `from`, a lock, a CTE, or `includes` with references raises
`ArgumentError`. A `select` in the scope is kept, so the records have only those
columns and the score.

The rules for later calls are the same as for
[`nearest_sparse`](sparse_vector.md#scopes-and-later-calls). NodeDB also raises
`ActiveRecord::StatementInvalid` for these:

- **Joins:** `joins`, `left_joins`, `eager_load` and `includes` with references.
  `includes` and `preload` work.
- **`distinct`**.
- **A subquery** next to `text_match`, as in
  `Post.where(author_id: Author.select(:id)).fts_search(...)`. Load the ids first
  and pass them as an Array.

`unscope(:where)` removes the text match with the other conditions.

## SQL emitted

```sql
SELECT "posts"."id", "posts"."title", "posts"."body",
       bm25_score("body", 'machine learning') AS nodedb_search_score
FROM "posts" WHERE (text_match("body", 'machine learning'))
ORDER BY bm25_score("body", 'machine learning') DESC LIMIT 20
```

With `fuzzy: true`, both functions get `fuzzy => true`.

## Language support

`fts_column` takes `language:`, and the adapter does not read it. It has no
effect on a search or on the index.
