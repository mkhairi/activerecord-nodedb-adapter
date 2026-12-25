# CRDT collections

`crdt: true` is an option of a document collection, strict or schemaless. It
is not an engine. The last write to a row wins. NodeDB can merge such a
collection with copies on devices. That sync is outside this gem.

```ruby
# Migration
create_document_strict :notes, engine_options: {crdt: true} do |t|
  t.text :id, primary_key: true
  t.text :title
  t.text :body
end

Note.create!(id: "a", title: "first", body: "text")
Note.create!(id: "a", title: "second")   # no error
Note.find("a").body                      # => nil
```

**Warning:** a second insert with the same id replaces the whole row. Columns
that you do not give become NULL. A plain collection raises `RecordNotUnique`.
The adapter does not check for the id first, because another client can insert
it after the check. Use a new id for each row, such as a UUID.

Do not create a unique index on a CRDT collection.

| Call | Result |
|------|--------|
| `create!` with a new id, `find`, `where`, `update!`, `destroy`, rollback | Work |
| `create!` or `insert_all!` with an id that exists | Replaces the whole row, without an error |
| `create!` without an id | Raises |
| `insert`, `insert_all`, `upsert`, `upsert_all` | Raise, `not supported` |
| `update_all`, `delete_all` on `where(id: ...)` | Work |
| `update_all`, `delete_all` with another condition, or with none | Raise, `target rows by primary key` |
| `increment!`, `update_counters` | Raise. Set the new value with `update!` |
| A write in a transaction that breaks a unique index | Raises `RecordNotUnique` at COMMIT. The whole transaction rolls back |
| `schema.rb` | Keeps the option, with [two limits](KNOWN_ISSUES.md#requires-user-awareness) |
| `crdt: true` on another engine | Raises |
