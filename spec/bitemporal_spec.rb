require "spec_helper"
require "socket"
require "securerandom"

RSpec.describe NodeDB::Bitemporal, :integration do
  shared_examples "bitemporal reads" do
    let(:conn) { ActiveRecord::Base.connection }
    let(:name) { "bt_spec_#{SecureRandom.hex(4)}" }

    before do
      conn.create_collection(name, engine: :document_strict, bitemporal: true, id: false) do |t|
        t.text :id, primary_key: true
        t.text :status
      end

      tname = name
      model = Class.new(ActiveRecord::Base) do
        include NodeDB::Bitemporal

        self.table_name = tname
        self.primary_key = "id"
        self.inheritance_column = :_type_disabled
      end
      stub_const("BtOrder", model)

      BtOrder.create!(id: "o1", status: "placed")
      BtOrder.find("o1").update!(status: "shipped")
      BtOrder.create!(id: "o2", status: "placed")
    end

    after { conn.drop_collection(name, if_exists: true) }

    it "plain reads see only the current version (upstream bitemporal read fix)" do
      expect(BtOrder.find("o1").status).to eq("shipped")
      expect(BtOrder.count).to eq(2)
    end

    describe ".versions" do
      it "returns every committed version with _ts_system, oldest first" do
        rows = BtOrder.versions
        expect(rows.length).to eq(3)
        expect(rows).to all(include("_ts_system", "_ts_valid_from", "_ts_valid_until"))
        o1_times = rows.select { |r| r["id"] == "o1" }.map { |r| r["_ts_system"].to_i }
        expect(o1_times.first).to be < o1_times.last

        o1_statuses = rows.select { |r| r["id"] == "o1" }.map { |r| r["status"] }
        expect(o1_statuses).to eq(%w[placed shipped])
      end
    end

    describe ".history" do
      it "returns one record's version trail" do
        trail = BtOrder.history("o1")
        expect(trail.map { |r| r["status"] }).to eq(%w[placed shipped])
        expect(trail.map { |r| r["id"] }.uniq).to eq(["o1"])
        expect(trail).to all(include("_ts_system"))
      end
    end

    # `version_rows` sorts by `_ts_system` alone, which needs this.
    it "stores one version for two updates of a row in one transaction" do
      BtOrder.transaction { %w[packed sent].each { |status| BtOrder.find("o1").update!(status: status) } }

      expect(BtOrder.history("o1").map { |r| r["status"] }).to eq(%w[placed shipped sent])
    end

    it "keeps an ignored column in the version rows" do
      BtOrder.ignored_columns = ["status"]

      expect(BtOrder.versions.map { |r| r["status"] }).to eq(%w[placed shipped placed])
    end

    it "persists destroy() and keeps the version trail (regression guard)" do
      BtOrder.find("o2").destroy

      expect(BtOrder.where(id: "o2").to_a).to be_empty
      expect(BtOrder.history("o2").map { |r| r["status"] }).to eq(["placed"])
    end

    it "exposes the delete tombstone on request" do
      BtOrder.find("o2").destroy

      expect(BtOrder.history("o2", include_tombstones: true).size).to eq(2)
      expect(BtOrder.versions.count { |r| r["id"] == "o2" }).to eq(1)
      expect(BtOrder.versions(include_tombstones: true).count { |r| r["id"] == "o2" }).to eq(2)
    end

    it "keeps history beyond the short-lived snapshot window" do
      expect { conn.execute("SELECT 1 FROM #{BtOrder.table_name} FOR SYSTEM_TIME AS OF 1 LIMIT 1") }.not_to raise_error
    end

    describe ".as_of" do
      it "returns the rows current at a past system time" do
        cutoff = BtOrder.history("o1").first["_ts_system"].to_i
        rows = BtOrder.as_of(cutoff)

        o1 = rows.find { |r| r["id"] == "o1" }
        expect(o1["status"]).to eq("placed")
      end

      it "does not show a version that is newer than the time" do
        first, last = BtOrder.history("o1").map { |r| r["_ts_system"].to_i }
        expect(last).to be > first # precondition

        rows = BtOrder.as_of(Time.at(0, last * 1000 - 400, :microsecond))
        expect(rows.find { |r| r["id"] == "o1" }["status"]).to eq("placed")
      end

      it "accepts a Time and returns current rows for a future instant" do
        rows = BtOrder.as_of(Time.now + 60)
        expect(rows.map { |r| r["id"] }).to contain_exactly("o1", "o2")
        expect(rows.find { |r| r["id"] == "o1" }["status"]).to eq("shipped")
      end
    end

    it "reads every field and the _ts_* columns of a schemaless collection" do
      sl = "bt_sl_#{SecureRandom.hex(4)}"
      conn.create_collection(sl, bitemporal: true)
      conn.execute("INSERT INTO #{sl} (id, a) VALUES ('x', 1)")
      conn.execute("UPDATE #{sl} SET a = 2 WHERE id = 'x'")
      tname = sl
      stub_const("BtDoc", Class.new(ActiveRecord::Base) do
        include NodeDB::Bitemporal

        self.table_name = tname
        self.primary_key = "id"
      end)

      rows = BtDoc.versions
      expect(rows.map { |r| r["a"].to_i }).to eq([1, 2])
      expect(rows).to all(include("_ts_system"))
    ensure
      conn.drop_collection(sl, if_exists: true)
    end
  end

  context "over pgwire" do
    include_examples "bitemporal reads"
  end

  # Over native, `SELECT * ... AS OF SYSTEM TIME NULL` names the _ts_*
  # columns on a document_strict collection.
  context "over native" do
    before(:all) do
      native_up = begin
        Socket.tcp("localhost", NodedbHelper::NATIVE_PORT, connect_timeout: 1) { true }
      rescue
        false
      end
      skip "NodeDB native port #{NodedbHelper::NATIVE_PORT} unreachable" unless native_up

      ActiveRecord::Base.establish_connection(
        adapter: "nodedb",
        transport: "native",
        host: "localhost",
        port: NodedbHelper::NATIVE_PORT,
        database: NodedbHelper::NODEDB_DATABASE,
        username: "nodedb",
        password: NodedbHelper::SUPERUSER_PASSWORD
      )
    end

    after(:all) { NodedbHelper.connect! }

    include_examples "bitemporal reads"
  end
end

# Needs no daemon.
RSpec.describe NodeDB::Bitemporal, ".system_time_ms" do
  it "rounds a time down, also before 1970, and keeps an Integer" do
    expect(described_class.system_time_ms(Time.at(1, 600, :microsecond))).to eq(1000)
    expect(described_class.system_time_ms(Time.at(1_798_136_059, 327_999, :microsecond))).to eq(1_798_136_059_327)
    expect(described_class.system_time_ms(Time.at(0, -400, :microsecond))).to eq(-1)
    expect(described_class.system_time_ms(DateTime.new(1970, 1, 1, 0, 0, Rational(1_9999, 10_000)))).to eq(1999)
    expect(described_class.system_time_ms(1_798_136_059_328)).to eq(1_798_136_059_328)
  end

  it "gives back each millisecond of a Time made from a Float" do
    all = (1_798_136_059_000...1_798_136_060_000).to_a

    expect(all.map { |ms| described_class.system_time_ms(Time.at(ms / 1000.0)) }).to eq(all)
  end
end
