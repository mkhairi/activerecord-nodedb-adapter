require "spec_helper"

RSpec.describe ActiveRecord::ConnectionAdapters::NodedbAdapter do
  let(:conn) { ActiveRecord::Base.connection }

  it "reports correct adapter name" do
    expect(conn.adapter_name).to eq("NodeDB")
  end

  it "reports a nodedb version string", :integration do
    expect(conn.nodedb_version).to match(/\d+\.\d+/)
  end

  describe "#current_database", :integration do
    it "is answered by the server with the connected database" do
      dbname = conn.instance_variable_get(:@connection_parameters)[:dbname]
      expect(conn.query_value("SELECT current_database()")).to eq(dbname.to_s)
      expect(conn.current_database).to eq(dbname.to_s)
    end
  end

  describe "#database_version", :integration do
    it "uses the stock libpq PQserverVersion() path" do
      libpq_version = conn.instance_variable_get(:@raw_connection).server_version

      expect(libpq_version).to be > 0
      expect(conn.get_database_version).to eq(libpq_version)
    end

    it "returns a version high enough for AR's PostgreSQL feature guards" do
      expect(conn.database_version).to be >= 120000
    end

    it "passes the stock minimum-version check" do
      expect { conn.check_version }.not_to raise_error
    end
  end

  describe "prepared statements", :integration do
    let(:name) { "test_adapter_prep_#{SecureRandom.hex(4)}" }

    before do
      conn.create_collection(name, engine: :document_strict, id: false) do |t|
        t.text :id, primary_key: true
        t.integer :n
        t.text :body
      end
      tname = name
      stub_const("PreparedWidget", Class.new(ActiveRecord::Base) do
        self.table_name = tname
        self.primary_key = "id"
      end)
    end

    after { conn.drop_collection(name, if_exists: true) }

    it "are on by default over pgwire" do
      expect(conn.prepared_statements).to be(true)
    end

    # Over the extended protocol, SELECT * on a schemaless collection
    # returns the undeclared fields too.
    it "leave undeclared schemaless fields readable by default" do
      loose = "#{name}_s"
      conn.create_collection(loose)
      conn.execute(%(INSERT INTO "#{loose}" (id, label) VALUES ('a', 'x')))
      stub_const("LooseWidget", Class.new(ActiveRecord::Base) do
        self.table_name = loose
        self.primary_key = "id"
      end)

      expect(LooseWidget.find("a").attributes).to include("label" => "x")
    ensure
      conn.drop_collection(loose, if_exists: true)
    end

    it "do not raise after a write whose SQL is not valid UTF-8" do
      expect {
        conn.execute(%(INSERT INTO "#{name}" (id, n, body) VALUES ('b', 2, 'caf\xE9')))
      }.not_to raise_error
    end

    context "when the database config turns them on" do
      let(:bind) { ActiveRecord::Relation::QueryAttribute.new("id", "a", ActiveRecord::Type::String.new) }

      around do |example|
        config = ActiveRecord::Base.connection_db_config.configuration_hash
        ActiveRecord::Base.establish_connection(config.merge(prepared_statements: true))
        example.run
      ensure
        NodedbHelper.connect!
      end

      it "are on" do
        expect(conn.prepared_statements).to be(true)
      end

      # NodeDB refreshes a prepared statement's columns after DDL, so the
      # adapter keeps its statement pool across schema changes.
      {execute: :execute, exec_query: :exec_query}.each do |label, entry|
        it "see a column added through #{label} after the statement was prepared" do
          sql = %(SELECT * FROM "#{name}" WHERE "id" = $1)
          PreparedWidget.create!(id: "a", n: 1)
          expect(conn.select_all(sql, "SQL", [bind], preparable: true).columns).not_to include("extra")

          conn.public_send(entry, %(ALTER TABLE "#{name}" ADD COLUMN extra TEXT))

          expect(conn.select_all(sql, "SQL", [bind], preparable: true).columns).to include("extra")
        end
      end

      it "see a column added by DDL that is not first in a batch" do
        sql = %(SELECT * FROM "#{name}" WHERE "id" = $1)
        PreparedWidget.create!(id: "a", n: 1)
        conn.select_all(sql, "SQL", [bind], preparable: true)

        conn.send(:execute_batch, [
          %(INSERT INTO "#{name}" (id, n) VALUES ('b', 2)),
          %(ALTER TABLE "#{name}" ADD COLUMN extra TEXT)
        ])

        expect(conn.select_all(sql, "SQL", [bind], preparable: true).columns).to include("extra")
      end

      # A migration runs on another connection or process. The adapter keeps
      # no hook for that, so the server's own refresh carries it.
      it "see a column another connection adds after the statement was prepared" do
        sql = %(SELECT * FROM "#{name}" WHERE "id" = $1)
        PreparedWidget.create!(id: "a", n: 1)
        conn.select_all(sql, "SQL", [bind], preparable: true)

        uri = URI.parse(NodedbHelper::NODEDB_URL)
        other = PG.connect(host: uri.host, port: uri.port || 6432, dbname: NodedbHelper::NODEDB_DATABASE,
          user: uri.user, password: uri.password)
        other.exec(%(ALTER TABLE "#{name}" ADD COLUMN extra TEXT))

        expect(conn.select_all(sql, "SQL", [bind], preparable: true).columns).to include("extra")
      ensure
        other&.close
      end

      it "see the columns CONVERT COLLECTION declares" do
        converted = "#{name}_c"
        conn.create_collection(converted)
        conn.execute(%(INSERT INTO "#{converted}" (id, n) VALUES ('a', 1)))
        sql = %(SELECT * FROM "#{converted}" WHERE "id" = $1)
        conn.select_all(sql, "SQL", [bind], preparable: true)

        conn.execute("CONVERT COLLECTION #{converted} TO document_strict (id TEXT, n INT)")

        expect(conn.select_all(sql, "SQL", [bind], preparable: true).columns).to include("n")
      ensure
        conn.drop_collection(converted, if_exists: true)
      end

      # INSERT ... RETURNING with the key as a bound parameter over the
      # extended protocol used to answer without a RowDescription. create!
      # sets the key, so it sends no RETURNING inside its transaction.
      # exec_insert sends the shape outside one.
      it "send INSERT ... RETURNING with a bound key and read the key back" do
        n = ActiveRecord::Relation::QueryAttribute.new("n", 1, ActiveRecord::Type::Integer.new)
        result = conn.exec_insert(%(INSERT INTO "#{name}" (id, n) VALUES ($1, $2)), "SQL", [bind, n], "id")

        expect(result.rows).to eq([["a"]])
        expect(PreparedWidget.find("a").n).to eq(1)
      end
    end
  end

  describe "#create_collection + #drop_collection", :integration do
    let(:name) { "test_adapter_#{SecureRandom.hex(4)}" }

    after { conn.drop_collection(name, if_exists: true) }

    it "creates and lists a schemaless collection" do
      conn.create_collection(name)
      expect(conn.collections).to include(name)
    end

    it "creates a timeseries collection" do
      conn.create_collection(name, engine: :timeseries)
      expect(conn.collections).to include(name)
    end

    it "creates a kv collection" do
      conn.create_collection(name, engine: :kv)
      expect(conn.collections).to include(name)
    end

    it "drops a collection" do
      conn.create_collection(name)
      conn.drop_collection(name)
      expect(conn.collections).not_to include(name)
    end

    it "creates a BITEMPORAL document_strict collection" do
      conn.create_collection(name, engine: :document_strict, bitemporal: true) do |t|
        t.text :id, primary_key: true
        t.text :title
      end

      expect(conn.collections).to include(name)
    end

    it "BITEMPORAL DDL projects user columns on plain and history reads" do
      conn.create_collection(name, engine: :document_strict, bitemporal: true, id: false) do |t|
        t.text :id, primary_key: true
        t.text :title
      end
      conn.execute("INSERT INTO #{name} (id, title) VALUES ('a', 'first')")

      plain = conn.select_all("SELECT * FROM #{name}").to_a
      expect(plain.first.keys).to contain_exactly("id", "title")

      history = conn.select_all("SELECT * FROM #{name} AS OF SYSTEM TIME NULL").to_a
      expect(history.first.keys).to include("id", "title", "_ts_system")
    end

    it "drop_collection(if_exists: true) is a no-op when collection is missing" do
      expect { conn.drop_collection("nope_#{SecureRandom.hex(4)}", if_exists: true) }
        .not_to raise_error
    end

    it "drop_collection(if_exists: true) drops an existing collection" do
      conn.create_collection(name)
      conn.drop_collection(name, if_exists: true)
      expect(conn.collections).not_to include(name)
    end

    it "keeps the existing collection with if_not_exists: true" do
      2.times { |i| conn.create_collection(name, engine: :document_strict, if_not_exists: true) { |t| t.text :"c#{i}" } }

      expect(conn.select_rows("DESCRIBE #{name}").map(&:first)).to include("c0")
      expect(conn.select_rows("DESCRIBE #{name}").map(&:first)).not_to include("c1")
      expect { conn.create_collection(name) }.to raise_error(ActiveRecord::StatementInvalid, /already exists/)
    end

    it "runs create_fts again with if_not_exists: true" do
      2.times { conn.create_fts(name, fulltext: [:body], if_not_exists: true) { |t| t.text :body } }

      expect(conn.show_indexes(name).map { |row| row["index_name"] }).to eq(["#{name}_body_ft"])
    end

    it "raises for an unknown option before it runs any SQL" do
      allow(conn).to receive(:execute).and_call_original
      calls = {
        create_collection: {retentoin: "7d"}, create_timeseries: {retention: "7d"}, create_kv: {id: :uuid},
        create_fts: {fulltext: [:body], force: true}, create_table: {engine: :kv, id: nil}
      }

      calls.each do |helper, options|
        key, value = options.to_a.last
        expect { conn.public_send(helper, name, **options) }.to raise_error(ArgumentError) { |error|
          expect(error.message).to include("option #{key}: #{value.inspect}.", "if_not_exists:", "engine_options:")
        }
      end
      expect(conn).not_to have_received(:execute)
    end

    it "takes the options that Rails adds to create_table in an old migration" do
      table = name
      migration = Class.new(ActiveRecord::Migration[7.0]) do
        define_method(:change) { create_table(table, engine: :document_strict, id: false) { |t| t.text :body } }
      end

      migration.new.then { |m| m.suppress_messages { m.migrate(:up) } }
      expect(conn.collections).to include(name)
    end
  end

  describe "pg_catalog vquery bypass", :integration do
    let(:name) { "vquery_bypass_#{SecureRandom.hex(4)}" }

    before do
      conn.create_collection(name, engine: :document_strict) do |t|
        t.text :id, primary_key: true
        t.text :title
      end
    end

    after { conn.drop_collection(name, if_exists: true) }

    it "tables returns the collection without hitting pg_class" do
      expect(conn.tables).to include(name)
    end

    it "primary_keys returns ['id'] without hitting pg_attribute joins" do
      expect(conn.primary_keys(name)).to eq(["id"])
    end

    # A collection with no `id` reports the column DESCRIBE flags as its
    # key. NodeDB rejects RETURNING on a columnar write inside a
    # transaction, so create! must still work once that key is known.
    it "primary_keys and create! use a columnar collection's non-id key" do
      cname = "#{name}_col"
      conn.create_collection(cname, engine: :columnar) do |t|
        t.column :sku, "TEXT PRIMARY KEY"
        t.integer :qty
      end
      model = Class.new(ActiveRecord::Base) do
        self.table_name = cname
        def self.name = "TestColumnarSku"
      end

      expect(conn.primary_keys(cname)).to eq(["sku"])
      model.create!(sku: "s1", qty: 3)
      expect(model.find("s1").qty).to eq(3)
    ensure
      conn.drop_collection(cname, if_exists: true)
    end

    # Columnar and spatial collections need `id` in every INSERT, and reject
    # RETURNING inside a transaction. create! sets `id`, so it reads nothing
    # back. insert_all there leaves off the RETURNING of the key. A raw
    # insert that sets the key leaves it off too, and returns nil.
    it "create! and insert_all write to columnar and spatial collections keyed id" do
      col = "#{name}_cid"
      sp = "#{name}_sid"
      vec = "#{name}_vid"
      conn.execute("CREATE COLLECTION #{col} (id TEXT PRIMARY KEY, qty INT) WITH (engine='columnar')")
      conn.execute("CREATE COLLECTION #{sp} (id TEXT PRIMARY KEY, geom GEOMETRY, label TEXT) WITH (engine='spatial')")
      conn.execute("CREATE COLLECTION #{vec} (id TEXT PRIMARY KEY, embedding VECTOR(3)) " \
        "WITH (engine='vector', vector_field='embedding', dim=3)")
      col_model = Class.new(ActiveRecord::Base) do
        self.table_name = col
        def self.name = "TestColumnarId"
      end
      sp_model = Class.new(ActiveRecord::Base) do
        self.table_name = sp
        def self.name = "TestSpatialId"
      end

      col_model.create!(id: "c1", qty: 3)
      sp_model.create!(id: "p1", label: "x")
      result = col_model.transaction { col_model.insert_all([{id: "c2", qty: 4}, {id: "c3", qty: 5}]) }
      sp_result = sp_model.transaction { sp_model.insert_all([{id: "p2", label: "y"}]) }
      raw_id = conn.transaction { conn.insert(%(INSERT INTO "#{col}" (id, qty) VALUES ('c4', 6))) }
      vec_id = conn.transaction { conn.insert(%(INSERT INTO "#{vec}" (id, embedding) VALUES ('v1', ARRAY[1.0, 2.0, 3.0]))) }

      expect(col_model.find("c1").qty).to eq(3)
      expect(sp_model.find("p1").label).to eq("x")
      expect(result.rows).to eq([])
      expect(sp_result.rows).to eq([])
      expect([raw_id, vec_id]).to eq([nil, nil])
      expect(col_model.order(:id).pluck(:id)).to eq(%w[c1 c2 c3 c4])
      expect(sp_model.order(:id).pluck(:id)).to eq(%w[p1 p2])
      expect(conn.select_values(%(SELECT id FROM "#{vec}"))).to eq(["v1"])
    ensure
      conn.drop_collection(col, if_exists: true)
      conn.drop_collection(sp, if_exists: true)
      conn.drop_collection(vec, if_exists: true)
    end

    it "indexes / foreign_keys / check_constraints return empty arrays" do
      expect(conn.indexes(name)).to eq([])
      expect(conn.foreign_keys(name)).to eq([])
      expect(conn.check_constraints(name)).to eq([])
    end

    it "load_additional_types is a no-op (vquery rejects pg_type.typelem)" do
      expect { conn.send(:load_additional_types, []) }.not_to raise_error
    end

    it "connection survives configure_connection without hitting typelem" do
      ActiveRecord::Base.connection.reconnect!
      expect(conn.execute("SHOW server_version").to_a).not_to be_empty
    end
  end

  # AR qualifies every hash condition. NodeDB used to match zero rows for a
  # qualified column in IN, NOT IN, BETWEEN and LIKE; these guard the shapes
  # AR sends, unchanged by the adapter.
  describe "qualified WHERE evaluation", :integration do
    let(:name) { "dequal_#{SecureRandom.hex(4)}" }

    before do
      conn.create_collection(name, engine: :document_strict, id: false) do |t|
        t.text :id, primary_key: true
        t.text :label
        t.integer :score
      end

      tname = name
      model = Class.new(ActiveRecord::Base) do
        self.table_name = tname
        self.primary_key = "id"
        self.inheritance_column = :_type_disabled
      end
      stub_const("DequalModel", model)
      DequalModel.create!(id: "r1", label: "alpha", score: 7)
      DequalModel.create!(id: "r2", label: "beta", score: 3)
    end

    after { conn.drop_collection(name, if_exists: true) }

    it "hash-where on a non-PK column finds rows (was silently empty)" do
      expect(DequalModel.where(label: "alpha").to_a.map(&:id)).to eq(["r1"])
    end

    it "conditional count works" do
      expect(DequalModel.where(score: 7).count).to eq(1)
    end

    it "casts attributes from the DESCRIBE types" do
      row = DequalModel.find("r1")

      expect(row.score).to eq(7)
      expect(DequalModel.columns_hash["score"].type).to eq(:integer)
    end

    it "where with an array finds rows, on the primary key and other columns" do
      expect(DequalModel.where(id: %w[r1 r2]).pluck(:id)).to contain_exactly("r1", "r2")
      expect(DequalModel.where(label: %w[alpha]).pluck(:id)).to eq(["r1"])
      expect(DequalModel.where(score: 7).or(DequalModel.where(score: 3)).count).to eq(2)
    end

    it "find with several ids returns them" do
      expect(DequalModel.find(%w[r1 r2]).map(&:id)).to contain_exactly("r1", "r2")
    end

    it "where.not with an array and a range predicate find rows" do
      expect(DequalModel.where.not(id: %w[r1]).pluck(:id)).to eq(["r2"])
      expect(DequalModel.where(score: 1..5).pluck(:id)).to eq(["r2"])
    end

    it "update_all with an array changes the rows" do
      expect(DequalModel.where(id: %w[r1]).update_all(label: "gamma")).to eq(1)
      expect(DequalModel.find("r1").label).to eq("gamma")
    end

    it "keeps a string literal that contains the qualifier" do
      literal = %("#{name}".label)
      DequalModel.create!(id: "r3", label: literal, score: 1)

      expect(DequalModel.where(label: [literal]).pluck(:label)).to eq([literal])
    end

    context "with a correlated subquery" do
      let(:other) { "dequal_other_#{SecureRandom.hex(4)}" }

      before do
        conn.execute(%(CREATE COLLECTION #{other} (id TEXT PRIMARY KEY, ref TEXT) WITH (engine='document_strict')))
        conn.execute(%(INSERT INTO #{other} (id, ref) VALUES ('o1', 'r1')))
      end

      after { conn.drop_collection(other, if_exists: true) }

      it "keeps the outer reference bound when the subquery reads another table" do
        rows = conn.select_values(<<~SQL.squish)
          SELECT "#{name}"."id" FROM "#{name}"
          WHERE EXISTS (SELECT 1 FROM "#{other}" WHERE "#{other}"."ref" = "#{name}"."id")
        SQL

        expect(rows).to eq(["r1"])
      end

      it "keeps the outer reference bound when the subquery aliases the same table" do
        DequalModel.create!(id: "r3", label: "r1", score: 1)

        rows = conn.select_values(<<~SQL.squish)
          SELECT "#{name}"."id" FROM "#{name}"
          WHERE EXISTS (SELECT 1 FROM "#{name}" "t2" WHERE "t2"."label" = "#{name}"."id")
        SQL

        expect(rows).to eq(["r1"])
      end

      it "filters qualified outer predicates around an uncorrelated subquery" do
        ids = conn.select_values(<<~SQL.squish)
          SELECT "#{name}"."id" FROM "#{name}"
          WHERE "#{name}"."id" IN (SELECT "#{other}"."ref" FROM "#{other}") AND "#{name}"."label" IN ('alpha')
        SQL

        expect(ids).to eq(["r1"])
      end

      it "filters through a subquery that reads the same table" do
        rows = DequalModel.where(id: DequalModel.where(label: %w[alpha]).select(:id)).where(score: [7])

        expect(rows.pluck(:id)).to eq(["r1"])
      end
    end

    it "counts a qualified IN inside the subquery that limit emits" do
      expect(DequalModel.where(id: %w[r1 r2]).limit(5).count).to eq(2)
    end

    it "filters a qualified IN behind a leading comment" do
      block = conn.select_values(%(/* tag */ SELECT "#{name}"."id" FROM "#{name}" WHERE "#{name}"."id" IN ('r1')))
      line = conn.select_values(%(-- tag\nSELECT "#{name}"."id" FROM "#{name}" WHERE "#{name}"."id" IN ('r1')))

      expect(block).to eq(["r1"])
      expect(line).to eq(["r1"])
    end

    it "keeps a literal behind a comment with an apostrophe" do
      literal = %("#{name}".label)
      DequalModel.create!(id: "r3", label: literal, score: 1)

      rows = conn.select_values(<<~SQL.squish)
        SELECT "#{name}"."label" FROM "#{name}"
        WHERE "#{name}"."id" IN ('r3') /* don't */ AND "#{name}"."label" = '#{literal}'
      SQL

      expect(rows).to eq([literal])
    end

    it "qualified Arel range predicates find rows" do
      rows = DequalModel.where(DequalModel.arel_table[:score].gteq(5)).to_a
      expect(rows.map(&:id)).to eq(["r1"])
    end

    it "grouped calculations work (max_identifier_length is not queried from the server)" do
      sums = DequalModel.group(:label).sum(:score).transform_values(&:to_f)
      expect(sums).to eq("alpha" => 7.0, "beta" => 3.0)
    end

    it "grouped counts keep their group keys (regression guard)" do
      expect(DequalModel.group(:label).count).to eq("alpha" => 1, "beta" => 1)
    end
  end

  # Regression guard: transactional DELETE was silently dropped (later:
  # left a PK point-lookup phantom) on collections with an explicit
  # NOT NULL PRIMARY KEY -- exactly what AR emits. destroy() must keep
  # persisting with no adapter override.
  describe "record.destroy", :integration do
    let(:name) { "txn_delete_#{SecureRandom.hex(4)}" }

    before do
      conn.create_collection(name, engine: :document_strict, id: false) do |t|
        t.text :id, primary_key: true
        t.text :title
      end

      tname = name
      model = Class.new(ActiveRecord::Base) do
        self.table_name = tname
        self.primary_key = "id"
        self.inheritance_column = :_type_disabled
      end
      stub_const("TxnDeleteModel", model)
      TxnDeleteModel.create!(id: "row1", title: "before delete")
    end

    after { conn.drop_collection(name, if_exists: true) }

    it "persists destroy() on a NOT NULL PRIMARY KEY collection" do
      TxnDeleteModel.find("row1").destroy

      expect(TxnDeleteModel.where(id: "row1").to_a).to be_empty
      # Point-lookup must not serve a phantom of the deleted row.
      expect(conn.select_all("SELECT id FROM #{name} WHERE id = 'row1'").to_a).to be_empty
    end
  end

  describe "#columns via Schema.normalize", :integration do
    let(:name) { "cols_spec_#{SecureRandom.hex(4)}" }

    after { conn.drop_collection(name, if_exists: true) }

    it "returns each declared column once, without internals" do
      conn.create_collection(name, engine: :document_strict) do |t|
        t.column :id, "TEXT PRIMARY KEY"
        t.text :label
      end

      names = conn.columns(name).map(&:name)
      expect(names).to eq(%w[id label])
    end
  end
end
