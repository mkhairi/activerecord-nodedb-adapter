# Hybrid Search

`hybrid_search` ranks rows by vector distance and by BM25 text score, and
fuses the two ranks with reciprocal rank fusion (`rrf_score`).

## Example

```ruby
# Migration
create_fts :docs, fulltext: [:body] do |t|
  t.text :id, primary_key: true
  t.text :topic
  t.text :body
  t.vector :embedding, dim: 3
end

# Model
class Doc < ApplicationRecord
  include NodeDB::Vector
  include NodeDB::FullTextSearch
  include NodeDB::HybridSearch
  vector_column :embedding, dim: 3
  fts_column :body
end

Doc.create!(id: "a", topic: "db", body: "raft quorum", embedding: [1, 0, 0])
Doc.create!(id: "b", topic: "db", body: "write-ahead log", embedding: [0.9, 0.1, 0])

hits = Doc.where(topic: "db").hybrid_search("raft quorum", embedding: [1, 0, 0], limit: 10)
hits.map { |doc| [doc.id, doc.search_score] }
# => [["a", 0.0165...], ["b", 0.0081...]]
```

## Arguments

| Argument | Meaning |
| -------- | ------- |
| `query` | The text to search for. An empty one raises. |
| `embedding:` | An Array of finite numbers. |
| `limit:` | A positive Integer, required. |
| `text:` | The `fts_column` to search. Optional when the model declares one. |
| `vector:` | The `vector_column` to search. Optional when the model declares one. |
| `k:` | The rank constants, vector first. Default `[60, 60]`. A larger one gives that signal less weight. Only the ratio counts: `[10, 10]` ranks as `[60, 60]`. |

A bad argument raises `ArgumentError`. NodeDB raises for an embedding of the
wrong dimension and for a text column without a fulltext index.

## Result

The result is a relation of records, best match first. A row without a text
match is in it too, ranked on its vector alone. `search_score` is the fused
score, a Float. It depends on ranks and not on distances, and NodeDB ranks the
rows that match the scope and `limit:`. So the score of one row changes with
the scope and with `limit:`. Do not compare it between searches. On a large
scope, `limit: 1` can return another row than the first of `limit: 10`.

The rules for scopes, for later calls such as `where` and `count`, for
`offset`, and for a model with its own `search_score` attribute are the same
as for [`nearest_sparse`](sparse_vector.md#scopes-and-later-calls).

## Vector engine

On a collection with `engine: :vector`, the vector attribute of each record is
nil. The other attributes and the order are right. Call `reload` to read the vector.

## Schemaless collections

NodeDB reports only `id` of a schemaless collection. The search selects the
attributes that the model declares:

```ruby
class Note < ApplicationRecord
  include NodeDB::Vector
  include NodeDB::FullTextSearch
  include NodeDB::HybridSearch
  vector_column :embedding, dim: 3
  fts_column :body
  attribute :body, :string
end
```

Create a fulltext index and a vector index. Without the vector index NodeDB
raises no error, ranks by text alone, and leaves out the rows without a text
match.

## SQL emitted

```sql
SELECT "docs"."id", "docs"."topic", "docs"."body", "docs"."embedding",
       rrf_score(vector_distance("embedding", ARRAY[1.0, 0.0, 0.0]),
                 bm25_score("body", 'raft quorum'), 60, 60) AS nodedb_search_score
FROM "docs" WHERE "docs"."topic" = 'db'
ORDER BY rrf_score(...) DESC LIMIT 10
```
