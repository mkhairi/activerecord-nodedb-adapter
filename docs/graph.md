# Graph Engine

NodeDB's graph engine is an overlay on document collections — nodes are
documents, edges are stored as an adjacency structure. 13 graph
algorithms built-in.

## Setup

```ruby
# Migration — edges need no extra DDL. Declaring name lets create! write it
create_collection :social_nodes do |t|
  t.text :id, primary_key: true
  t.text :name
end

# Model
class SocialNode < ApplicationRecord
  include NodeDB::Graph
  self.table_name = "social_nodes"
end
```

## Operations

```ruby
# Insert nodes (standard AR)
SocialNode.create!(id: "alice", name: "Alice")
SocialNode.create!(id: "bob",   name: "Bob")

# Insert a directed edge
SocialNode.graph_insert_edge(from: "alice", to: "bob", type: "follows",
                             properties: { since: 2024 })

# Traverse from a node — returns an Array of reachable node ids
SocialNode.graph_traverse(from: "alice", depth: 2)
SocialNode.graph_traverse(from: "alice", depth: 1, direction: :outbound)

# Follow only some edge types
SocialNode.graph_traverse(from: "alice", depth: 2, type: "follows")
SocialNode.graph_traverse(from: "alice", depth: 2, type: ["follows", "likes"])

# Shortest path, as node ids
SocialNode.graph_path(from: "alice", to: "bob", type: "follows", max_depth: 6)
# => ["alice", "bob"], or [] when no path fits inside max_depth

# Run an algorithm
SocialNode.graph_algo(:pagerank, damping: 0.85, iterations: 20, tolerance: 1e-7)
SocialNode.graph_algo(:pagerank, personalization: { "alice" => 1.0, "bob" => 0.5 })
SocialNode.graph_algo(:betweenness)
SocialNode.graph_algo(:sssp, from: "alice")    # hop distance from one node

# Delete an edge
SocialNode.graph_delete_edge(from: "alice", to: "bob", type: "follows")
```

`graph_insert_edge`, `graph_delete_edge`, `graph_traverse` and `graph_path`
raise `ArgumentError` for a node id that is `nil` or blank. An edge type must
be a non-blank String or Symbol. `depth:` and `max_depth:` must be
non-negative Integers. A `weight` property that is a `BigDecimal` or a
`Rational` is sent as a Float, and must be finite as a Float. NodeDB reads a
text weight as 1.0.

### Records as node ids

The same four helpers take a record as a node id and send its `id`. The helper
sends the value of the primary key of that class.

```ruby
alice = SocialNode.find("alice")
SocialNode.graph_traverse(from: alice, depth: 2)
```

The record's class must use the table of the model. A record of a subclass or
parent on that table is accepted. A record of another table, without an id, or
with a composite primary key raises `ArgumentError`.

### Edge types and paths

`type:` filters `graph_traverse` and `graph_path` by edge type. It takes a
String, a Symbol, or an Array or Set of them. `nil` follows every type. An
empty list raises `ArgumentError`.

`graph_path` returns the shortest path that follows the edge direction from
`from:` to `to:`, both included. `[]` means that no path fits inside
`max_depth:`. A `weight` other than 1.0 on a crossed edge makes it a weighted
search.

The server limits `depth:` and `max_depth:` with the tenant quota
`max_graph_depth`, 10 on a fresh server. A larger value raises
`ActiveRecord::StatementInvalid`.

The server also stops a walk at 100,000 nodes by default (`max_visited`).
`graph_traverse` then returns the nodes it has, and `graph_path` returns `[]`.
`graph_path` also returns `[]` when `from:` and `to:` differ and one of them
has no edge in the collection.

### Load the records

The helpers return ids. Load the records with `where`:

```ruby
ids = SocialNode.graph_path(from: "alice", to: "bob")
nodes = SocialNode.where(id: ids).index_by { |node| node.id.to_s }
path = ids.filter_map { |id| nodes[id] }   # in path order
```

`where` does not keep the order of the ids. A scope on this query filters only
the rows it loads. The walk itself ignores the scope, so a path or a traversal
can cross nodes that the scope hides.

### Row scope

The `graph_*` helpers work on the nodes and edges of the whole collection.
They cannot apply a row scope, so `SocialNode.where(tenant_id: 1).graph_traverse(...)`
returns nodes of every tenant. A `default_scope` is ignored too.

## Edge-store counters

Persistent O(1) counters per collection via `SHOW GRAPH STATS`:

```ruby
SocialNode.graph_stats
# => [{ "collection" => "social_nodes", "node_count" => 4,
#       "edge_count" => 2, "distinct_label_count" => 1,
#       "labels" => "[{\"count\":2,\"label\":\"follows\"}]" }]

SocialNode.graph_stats(verbose: true)          # one row per (collection, label)
SocialNode.graph_stats(as_of: 1.hour.ago.to_i * 1000)

ActiveRecord::Base.connection.graph_stats      # tenant-wide, all collections
```

## SQL emitted

```sql
GRAPH INSERT EDGE IN social_nodes FROM 'alice' TO 'bob' TYPE 'follows' PROPERTIES '{"since":2024}'
GRAPH TRAVERSE IN social_nodes FROM 'alice' DEPTH 2 DIRECTION both
GRAPH TRAVERSE IN social_nodes FROM 'alice' DEPTH 2 DIRECTION both LABEL 'follows', 'likes'
GRAPH PATH IN social_nodes FROM 'alice' TO 'bob' MAX_DEPTH 6 LABEL 'follows'
GRAPH ALGO PAGERANK ON social_nodes DAMPING 0.85 PERSONALIZATION {"alice":1.0,"bob":0.5}
GRAPH DELETE EDGE IN social_nodes FROM 'alice' TO 'bob' TYPE 'follows'
SHOW GRAPH STATS 'social_nodes'
```

The concern passes the **bare** collection name in the `IN` / `ON`
clauses. A double-quoted name reaches the same edge store there.
`SHOW GRAPH STATS` takes only a single-quoted name. It rejects a bare or
double-quoted name with a syntax error.

## Supported algorithms

`pagerank` (with optional `personalization:`), `wcc`,
`label_propagation` (alias `community`), `lcc`, `sssp`, `betweenness`,
`closeness`, `harmonic`, `degree`, `louvain`, `triangles`, `diameter`,
`kcore`

`sssp` needs `from:`, the id of the source node. It returns one row per
node with `node_id` and `distance`. Any other name raises
`unknown graph algorithm`.

## Known limitations (current upstream)

- **No MATCH helper yet** — upstream's Cypher-style
  `MATCH ... IN <collection>` now honours the collection scope, but the
  concern doesn't expose a builder for it.
- A scoped `SHOW GRAPH STATS '<name>'` against a dropped collection
  errors with "collection is deactivated" rather than returning an
  empty row; the unscoped form simply omits it.
