# Key-Value Engine

NodeDB KV provides O(1) lookups, TTL, sorted indexes, and SQL queryability.

## Setup

```ruby
# Migration
create_collection :kv_sessions, engine: :kv

# Model
class KvSession < ApplicationRecord
  include NodeDB::KV
  self.primary_key = :key
  self.table_name  = "kv_sessions"
end
```

## Operations

```ruby
# Set a value (with optional TTL in seconds)
KvSession.kv_set("sess_abc", "user_id:42", ttl: 3600)

# Get a value
KvSession.kv_get("sess_abc")  # => "user_id:42"

# Check existence
KvSession.kv_exists?("sess_abc")  # => true

# Delete
KvSession.kv_delete("sess_abc")

# Standard AR queries still work (KV is SQL-queryable)
KvSession.where("key LIKE 'sess_%'").count
```

## SQL emitted

```sql
INSERT INTO kv_sessions (key, value, ttl) VALUES ('sess_abc', 'user_id:42', 3600)
  ON CONFLICT (key) DO UPDATE SET value = 'user_id:42'
SELECT * FROM kv_sessions WHERE key = 'sess_abc'
DELETE FROM kv_sessions WHERE key = 'sess_abc'
```

`ttl:` is in seconds and must be positive. A `kv_set` without `ttl:`
clears an existing TTL.

`kv_set` writes one key per statement, so each key keeps its own TTL.
Keep that shape in raw SQL. On upstream `0a23cba1a`, a multi-row
`INSERT` or `UPSERT` gives every row one TTL. NodeDB uses the last
non-NULL `ttl` in the statement. A row with a longer or NULL `ttl`
expires early. A row with a shorter `ttl` outlives it. `insert_all` and
`upsert_all` raise `ArgumentError` when the rows carry different `ttl`
values. A `where(ttl: n)` scope sets one `ttl` on every row, so that
batch works. A batch that shares one `ttl` works too. Inside a
transaction, `insert_all` and `upsert_all` return no rows. NodeDB
rejects `RETURNING` on a KV write there.
