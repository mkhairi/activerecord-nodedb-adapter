# Timeseries Engine

NodeDB's timeseries engine is optimised for append-heavy time data: ILP ingest,
continuous aggregation, PromQL, and time-bucketed queries.

## Setup

```ruby
# Migration. The scopes below read a TIME_KEY column named `timestamp`.
create_timeseries :metrics do |t|
  t.column :timestamp, "TIMESTAMP TIME_KEY"
  t.column :host, :text
  t.column :cpu, :float
end

# Model
class Metric < ApplicationRecord
  include NodeDB::Timeseries
  self.primary_key = nil  # timeseries collections have no surrogate PK
end
```

## Queries

```ruby
# Filter by time range
Metric.since(1.hour.ago)
Metric.until_time(Time.current)
Metric.since(1.hour.ago).until_time(30.minutes.ago)

# Combine with standard AR scopes
Metric.since(1.day.ago).where(host: "web-01").order(:timestamp)

# time_bucket — returns a SQL fragment for use in select/group
Metric.select(Metric.time_bucket("5 minutes"))
      .select("host, AVG(cpu) AS avg_cpu")
      .group("bucket, host")
      .order("bucket")
```

## SQL emitted (simplified)

```sql
-- since(Time.utc(2026, 5, 9, 9)) compares epoch milliseconds
SELECT * FROM metrics WHERE timestamp > 1778317200000
SELECT time_bucket('5 minutes', timestamp) AS bucket, host, AVG(cpu) AS avg_cpu
  FROM metrics GROUP BY bucket, host ORDER BY bucket
```

## time_bucket options

```ruby
Metric.time_bucket("1 hour")                  # time_bucket('1 hour', timestamp) AS bucket
Metric.time_bucket("5 minutes", as: :window)  # time_bucket('5 minutes', timestamp) AS window
```

The interval holds only digits, letters and spaces, with at least one
digit or letter. `as:` is a bare identifier. Anything else raises `ArgumentError`.
