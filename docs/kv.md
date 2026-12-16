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
INSERT INTO "kv_sessions" (key, value, ttl) VALUES ('sess_abc', 'user_id:42', 3600)
  ON CONFLICT (key) DO UPDATE SET value = 'user_id:42'
SELECT * FROM "kv_sessions" WHERE key = 'sess_abc'
DELETE FROM "kv_sessions" WHERE key = 'sess_abc'
```

`ttl:` is in seconds and must be positive. A `kv_set` without `ttl:`
clears an existing TTL.

`kv_set` writes one key per statement. A multi-row `INSERT` or
`UPSERT`, and `insert_all` or `upsert_all`, keeps each row's own `ttl`.
Upstream builds before `05905cb68` give every row the last non-NULL
`ttl` in the statement, so a row can expire early. A `where(ttl: n)`
scope sets one `ttl` on every row. Inside a
transaction, `insert_all` and `upsert_all` return no rows. NodeDB
rejects `RETURNING` on a KV write there.
