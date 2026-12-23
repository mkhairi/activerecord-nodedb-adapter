require "spec_helper"

# Batch inserts ride the inherited PostgreSQL code paths: one
# multi-row VALUES statement, ON CONFLICT DO NOTHING for insert_all,
# ON CONFLICT ... DO UPDATE for upsert_all. These pin the behaviour on
# live NodeDB so an upstream regression (or an adapter override) shows
# up here instead of in an app.
RSpec.describe "insert_all / upsert_all", :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:collection_name) { "test_ia_#{SecureRandom.hex(4)}" }
  let(:model) do
    tname = collection_name
    Class.new(ActiveRecord::Base) do
      self.table_name = tname
      def self.name = "TestInsertAll"
    end
  end

  before(:each) do
    conn.create_collection(collection_name, engine: :document_strict) do |t|
      t.column :id, "TEXT PRIMARY KEY"
      t.text :label
    end
  end

  after(:each) { conn.drop_collection(collection_name, if_exists: true) }

  it "insert_all! writes multiple rows in one statement" do
    model.insert_all!([{id: "a", label: "x"}, {id: "b", label: "y"}])
    expect(model.order(:id).pluck(:id, :label)).to eq([%w[a x], %w[b y]])
  end

  it "insert_all skips conflicting rows and keeps the rest" do
    model.insert_all!([{id: "a", label: "x"}])
    model.insert_all([{id: "a", label: "dup"}, {id: "c", label: "z"}])

    expect(model.find_by(id: "a").label).to eq("x")
    expect(model.find_by(id: "c").label).to eq("z")
  end

  it "upsert_all updates the conflicting row" do
    model.insert_all!([{id: "a", label: "x"}])
    model.upsert_all([{id: "a", label: "x2"}], unique_by: :id)

    expect(model.find_by(id: "a").label).to eq("x2")
  end

  it "returns the primary key through RETURNING" do
    result = model.insert_all!([{id: "a", label: "x"}])
    expect(result.rows).to eq([["a"]])
  end

  # Document collections accept RETURNING inside a transaction. The adapter
  # leaves it on there.
  it "returns the primary key through RETURNING inside a transaction" do
    result = model.transaction { model.insert_all!([{id: "a", label: "x"}]) }
    expect(result.rows).to eq([["a"]])
  end

  it "connection.insert with raw SQL inside a transaction returns the id it wrote" do
    id = conn.transaction { conn.insert(%(INSERT INTO "#{collection_name}" (id, label) VALUES ('a', 'x'))) }
    values = conn.transaction do
      conn.insert(%(INSERT INTO "#{collection_name}" (id, label) VALUES ('b', 'y')), nil, nil, nil, nil, [], returning: ["id"])
    end

    expect([id, values]).to eq(["a", ["b"]])
  end

  # A KV collection has no `id`. Its key column carries DESCRIBE's
  # primary_key flag, which Rails needs as the ON CONFLICT target.
  context "on a KV collection" do
    let(:kv_name) { "test_ia_kv_#{SecureRandom.hex(4)}" }
    let(:kv_model) do
      tname = kv_name
      Class.new(ActiveRecord::Base) do
        self.table_name = tname
        self.primary_key = :key
        def self.name = "TestInsertAllKV"
      end
    end

    before { conn.create_collection(kv_name, engine: :kv) }
    after { conn.drop_collection(kv_name, if_exists: true) }

    it "reports the key column as the primary key from one DESCRIBE" do
      describes = 0
      count = ->(*, payload) { describes += 1 if payload[:sql].start_with?("DESCRIBE") }
      keys = ActiveSupport::Notifications.subscribed(count, "sql.active_record") { conn.primary_keys(kv_name) }

      expect(keys).to eq(["key"])
      expect(describes).to eq(1)
    end

    it "insert_all outside a transaction returns the keys" do
      result = kv_model.insert_all([{key: "a", value: "x"}, {key: "b", value: "y"}])
      expect(result.rows.sort).to eq([["a"], ["b"]])
    end

    # NodeDB rejects RETURNING on a KV write inside a transaction. There the
    # adapter leaves off a RETURNING of the key, so the result has no rows.
    it "insert_all and upsert_all work inside a transaction and return no rows" do
      results = kv_model.transaction do
        [
          kv_model.insert_all([{key: "a", value: "x"}, {key: "b", value: "y"}]),
          kv_model.upsert_all([{key: "a", value: "x2"}]),
          kv_model.insert_all([{key: "c", value: "z"}], returning: :key)
        ]
      end

      expect(results.map(&:rows)).to eq([[], [], []])
      expect(kv_model.order(:key).pluck(:key, :value)).to eq([%w[a x2], %w[b y], %w[c z]])
    end

    it "insert_all with another returning list inside a transaction raises" do
      expect {
        kv_model.transaction { kv_model.insert_all([{key: "a", value: "x"}], returning: %w[key value]) }
      }.to raise_error(ActiveRecord::StatementInvalid, /RETURNING is not supported inside an explicit transaction/)
      expect(kv_model.count).to eq(0)
    end

    it "insert_all skips conflicting keys and keeps the rest" do
      kv_model.insert_all!([{key: "a", value: "x"}, {key: "b", value: "y"}])
      kv_model.insert_all([{key: "a", value: "dup"}, {key: "c", value: "z"}])

      expect(kv_model.order(:key).pluck(:key, :value)).to eq([%w[a x], %w[b y], %w[c z]])
    end

    it "upsert_all updates the conflicting key and inserts the new one" do
      kv_model.insert_all!([{key: "a", value: "x"}])
      kv_model.upsert_all([{key: "a", value: "x2"}, {key: "b", value: "y"}])

      expect(kv_model.order(:key).pluck(:key, :value)).to eq([%w[a x2], %w[b y]])
    end

    it "insert_all with returning: false works inside a transaction" do
      kv_model.transaction do
        kv_model.insert_all([{key: "a", value: "x"}, {key: "b", value: "y"}], returning: false)
      end

      expect(kv_model.order(:key).pluck(:key)).to eq(%w[a b])
    end

    it "connection.insert with raw SQL works inside a transaction" do
      conn.transaction { conn.insert("INSERT INTO #{kv_name} (key, value) VALUES ('a', 'x')") }

      expect(kv_model.pluck(:key)).to eq(["a"])
    end

    # Each row of a multi-row KV write keeps its own ttl.
    context "with a declared ttl column" do
      let(:ttl_name) { "test_ia_kvttl_#{SecureRandom.hex(4)}" }
      let(:ttl_model) do
        tname = ttl_name
        Class.new(ActiveRecord::Base) do
          self.table_name = tname
          def self.name = "TestInsertAllKvTtl"
        end
      end

      before { conn.execute("CREATE COLLECTION #{ttl_name} (key TEXT PRIMARY KEY, value TEXT, ttl INT) WITH (engine='kv')") }
      after { conn.drop_collection(ttl_name, if_exists: true) }

      it "keeps each row's own ttl in insert_all and upsert_all" do
        inserted = ttl_model.insert_all([{key: "a", value: "x", ttl: 3600}, {key: "b", value: "y", ttl: 2}, {key: "c", value: "z", ttl: nil}])
        upserted = ttl_model.upsert_all([{key: "d", value: "x", ttl: 3600}, {key: "e", value: "y", ttl: 2}])
        # The returned keys show the writes. A slow read can miss the 2-second rows.
        expect((inserted.rows + upserted.rows).flatten.sort).to eq(%w[a b c d e])

        # The 2-second rows expire. The 3600-second and NULL-ttl rows stay.
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
        keys = ttl_model.order(:key).pluck(:key)
        while keys.size > 3 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          sleep 0.5
          keys = ttl_model.order(:key).pluck(:key)
        end
        expect(keys).to eq(%w[a c d])
      end

      # A where scope's ttl overwrites every row's ttl, so the rows share it.
      it "takes the ttl from a where scope over the row values" do
        ttl_model.where(ttl: 3600).insert_all([{key: "a", value: "x", ttl: 1}, {key: "b", value: "y", ttl: 2}])

        sleep 4
        expect(ttl_model.order(:key).pluck(:key)).to eq(%w[a b])
      end

      it "writes a batch whose rows share one ttl" do
        ttl_model.insert_all!([{key: "a", value: "x", ttl: 3600}, {key: "b", value: "y", ttl: 3600}])

        expect(ttl_model.order(:key).pluck(:key)).to eq(%w[a b])
      end
    end
  end
end
