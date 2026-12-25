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
Post.fts_search("machine learning", limit: 20)
# => [{ "id" => "..." }, ...]

Post.fts_search("deep learning", column: :title, limit: 5)
Post.fts_search("nural networks", fuzzy: true, limit: 10)   # typo-tolerant
```

`fts_search` returns an Array of `{ "id" => ... }` hashes — NodeDB
filters server-side via the `text_match()` predicate and the helper
projects only `id`. Load full records with a follow-up query:

```ruby
ids = Post.fts_search("machine learning").map { |r| r["id"] }
Post.where(id: ids)
```

`search_vector` and `fts_search` accept only a plain column name.
`limit:` must be a positive Integer.

## Scopes

`fts_search` applies the scope it is called on: `where`, `none`, a
`default_scope` and the type of an STI subclass. It keeps the order of the
scope.

```ruby
Post.where(tenant_id: 1).fts_search("machine learning")
```

A scope with a limit, an offset, a join, a group, `having`, `distinct`, a
custom `from`, a lock, a CTE, or `includes` with references raises
`ArgumentError`. Use the `limit:` argument for a limit. A `select` in the scope
is ignored, so an order by one of its aliases raises
`ActiveRecord::StatementInvalid`.

NodeDB rejects a subquery next to `text_match`, so
`Post.where(author_id: Author.select(:id)).fts_search(...)` raises
`ActiveRecord::StatementInvalid`. Load the ids first and pass them as an Array.

## SQL emitted

```sql
SELECT id FROM "posts" WHERE (text_match(body, 'machine learning')) LIMIT 20
SELECT id FROM "posts" WHERE (text_match(title, 'deep learning')) LIMIT 5
SELECT id FROM "posts" WHERE (text_match(body, 'nural networks', fuzzy => true)) LIMIT 10
SELECT id FROM "posts" WHERE ("posts"."tenant_id" = 1) AND (text_match(body, 'machine learning')) LIMIT 20
```

## Language support

Pass any NodeDB-supported language to `fts_column`: `english`,
`spanish`, `french`, `german`, `portuguese`, `chinese`, `japanese`,
`korean`, and 19 more. See the NodeDB docs for the full list.
