# Vector Search

NodeDB's vector engine supports HNSW indexing with SQ8/PQ quantization
and cosine, dot-product, and Euclidean distance metrics.

## Setup

```ruby
# Migration
create_collection :articles
create_vector_index :idx_articles_emb,
  on: :articles, column: :embedding, metric: :cosine, dim: 384

# Model
class Article < ApplicationRecord
  include NodeDB::Vector
  vector_column :embedding, dim: 384
end
```

## Nearest-neighbour search

```ruby
Article.search_vector(:embedding, query_embedding, limit: 10)
# => [{ "surrogate" => 12, "distance" => 0.043 }, ...]

# With a filter (safe SQL fragment, no user input; keep columns unqualified)
Article.search_vector(:embedding, query_embedding, limit: 5, filter: "published = true")
```

`search_vector` returns an Array of `{ "id", "surrogate", "distance" }`
hashes. NodeDB's `SEARCH ... USING VECTOR()` returns the document id and
the internal surrogate id plus the distance — it does **not** project
other document fields, and `SEARCH` cannot be wrapped in a subquery.
Look up content with a follow-up query when needed.

The `SEARCH` parser rejects a quoted collection name (a quoted column
is accepted since upstream `7bd4d24b6`), so the concern emits bare
table/column names.

## SQL emitted

```sql
SEARCH articles USING VECTOR(embedding, ARRAY[0.1, 0.2, ...], 10)
SELECT * FROM articles WHERE (published = true) ORDER BY vector_distance(embedding, ARRAY[0.1, 0.2, ...]) LIMIT 5
```

NodeDB rejects a `SEARCH` statement with a trailing `WHERE`, so a
filtered search emits the `SELECT` that `SEARCH` rewrites into.

## Index options

| Option | Values | Default |
|--------|--------|---------|
| `metric` | `:cosine`, `:dot`, `:euclidean` | `:cosine` |
| `dim` | integer | required |

On upstream `0a23cba1a`, NodeDB accepts the `metric`, but search ignores
it. `search_vector` ranks by squared L2 for every metric, and
`distance` is the squared L2 distance.

- **Unit-length vectors:** store unit-length embeddings and query with a
  unit-length vector. The order then matches cosine. Half the `distance`
  is the cosine distance.
- **Cosine distance:** for other vectors, query
  `ORDER BY vector_cosine_distance(embedding, ARRAY[...]) LIMIT k`
  through `select_all`. Whether that path uses the HNSW index is
  unconfirmed.

See [Known issues](KNOWN_ISSUES.md).
