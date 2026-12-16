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
`ActiveRecord::StatementInvalid` with `vector index on '<collection>'
(<column>) does not exist`. With `filter:` it raises no error and
returns rows with a `nil` `distance`. An index created after the rows
exist covers those rows. A `document_strict` collection with a declared
`VECTOR(n)` column needs no index (checked in psql).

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
hashes: the document id, the internal surrogate id and the distance. On a
schemaless collection, NodeDB's `SEARCH ... USING VECTOR()` result also
carries the document's other fields. The hashes leave them out. Look up
content with a follow-up query when needed.

`search_vector` emits the collection and column names without quotes.
NodeDB folds an unquoted name to lower case. On a collection with
upper-case letters in its name, `search_vector` raises
`ActiveRecord::StatementInvalid` because the collection does not exist.
`SEARCH` itself accepts a quoted name, so write the SQL by hand there.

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
