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

A schemaless collection needs a vector index before `search_vector`
runs. With no index, `search_vector` raises
`ActiveRecord::StatementInvalid` with `not found`. With `filter:` it
raises no error and returns rows with a `nil` `distance`. A collection
created again under a dropped name returns `[]` when the dropped one
had a vector index. An index created after the rows exist covers those
rows. A `document_strict` collection with a declared `VECTOR(n)` column
needs no index (checked in psql).
See [Known issues](KNOWN_ISSUES.md).

## Writing vectors

A `VECTOR(n)` column takes a Ruby array of numbers. `create!` and
`update!` write it on a schemaless, `document_strict` or vector-engine
collection. `insert_all` writes it on the last two.

```ruby
create_collection :items, engine: :vector, id: false,
  engine_options: {vector_field: "embedding", dim: 3} do |t|
  t.text :id, primary_key: true
  t.vector :embedding, dim: 3
end

Item.create!(id: "a", embedding: [0.1, 0.2, 0.3])
```

The vector engine accepts only an array. The adapter writes the value
as an `ARRAY[...]` literal, or binds it as a `float8[]` parameter. Every
`INSERT` on a vector-engine collection must set the vector field.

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

`search_vector` ranks by the index `metric` and returns its
`distance`:

- **`:cosine`:** the cosine distance.
- **`:dot`:** the negative inner product.
- **`:euclidean`:** the squared L2 distance.

Upstream builds before `05905cb68` ignore the `metric` and rank by
squared L2 for every metric.
