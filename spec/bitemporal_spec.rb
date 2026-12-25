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
        t.integer :n
        t.datetime :seen_at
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

      let(:past) { BtOrder.history("o1").first["_ts_system"].to_i }

      it "returns a read-only relation that reads the old state" do
        old = BtOrder.as_of(past)

        expect(old).to be_a(ActiveRecord::Relation)
        expect(old).to be_readonly
        expect(old.where(status: "placed").pluck(:id)).to eq(["o1"])
        expect(old.count).to eq(1)
        expect(old.find("o1")).to be_readonly
        expect(old.find("o1").status).to eq("placed")
        expect(old.order(id: :desc).limit(1).map(&:status)).to eq(["placed"])
        expect(old.exists?("o2")).to be(false)
        expect(old.where(status: "shipped")).to be_empty
      end

      it "applies a select of the scope" do
        row = BtOrder.select(:id).as_of(past).to_a.first

        expect(row.attributes).to eq("id" => "o1")
      end

      it "keeps a literal OR of the scope apart from a later where" do
        either = BtOrder.where(Arel.sql("id = ? OR id = ?", "o1", "o2"))

        expect(either.as_of(Time.now + 60).where(status: "placed").pluck(:id)).to eq(["o2"])
      end

      it "yields each record to a load block" do
        ids = []
        BtOrder.as_of(past).load { |record| ids << record.id }

        expect(ids).to eq(["o1"])
      end

      it "reads current rows after unscope(:from), except and only, and keeps the guard" do
        old = BtOrder.as_of(past)

        [old.unscope(:from), old.except(:from, :extending), old.only(:where)].each do |current|
          expect(current.count).to eq(2)
          expect { current.delete_all }.to raise_error(ArgumentError, /read-only relation/)
        end
        expect(BtOrder.count).to eq(2)
      end

      it "raises for a limit in the scope" do
        expect { BtOrder.limit(1).as_of(past) }.to raise_error(ArgumentError, /limit of the scope/)
      end
    end

    describe ".as_of as a subquery" do
      let(:past) { BtOrder.history("o1").first["_ts_system"].to_i }
      let(:old) { BtOrder.as_of(past) }
      let(:refusal) { [ArgumentError, /does not work as a subquery.*Use pluck first/] }

      forms = {
        "where" => ->(old) { BtOrder.where(id: old.where(status: "placed").select(:id)) },
        "where without a select" => ->(old) { BtOrder.where(id: old) },
        "where.not" => ->(old) { BtOrder.where.not(id: old.where(status: "placed").select(:id)) },
        "rewhere" => ->(old) { BtOrder.where(id: "o1").rewhere(id: old.select(:id)) },
        "an as_of outer relation" => ->(old) { old.where(id: old.select(:id)) },
        "unscope(:from)" => ->(old) { BtOrder.where(id: old.unscope(:from).select(:id)) },
        "only(:where)" => ->(old) { BtOrder.where(id: old.only(:where)) }
      }

      forms.each do |form, call|
        it "raises in #{form}" do
          expect { call.call(old) }.to raise_error(*refusal)
        end
      end

      bound = {
        "a ? value" => ->(old) { BtOrder.where("id IN (?)", old) },
        "a named value" => ->(old) { BtOrder.where("id IN (:ids)", ids: old) },
        "where.not with a ? value" => ->(old) { BtOrder.where.not("id IN (?)", old) },
        "having with a ? value" => ->(old) { BtOrder.group(:id).having("id IN (?)", old) }
      }

      bound.each do |form, call|
        it "raises for #{form}" do
          expect { call.call(old.select(:id)) }.to raise_error(*refusal)
        end
      end

      it "leaves a plain relation as a ? value alone" do
        placed = BtOrder.where(status: "placed").select(:id)

        expect(BtOrder.where("id IN (?)", placed).pluck(:id)).to eq(["o2"])
        expect(BtOrder.where("id IN (:ids)", ids: placed).pluck(:id)).to eq(["o2"])
      end

      it "raises for an outer model without the concern" do
        other = "bt_other_#{SecureRandom.hex(4)}"
        conn.create_collection(other, engine: :document_strict, id: false) do |t|
          t.text :id, primary_key: true
          t.text :order_id
        end
        tname = other
        stub_const("BtItem", Class.new(ActiveRecord::Base) do
          self.table_name = tname
          self.primary_key = "id"
        end)

        expect { BtItem.where(order_id: old.select(:id)) }.to raise_error(*refusal)
      ensure
        conn.drop_collection(other, if_exists: true)
      end

      it "gives the current rows of the old ids after pluck" do
        ids = old.where(status: "placed").pluck(:id)

        expect(BtOrder.where(id: ids).pluck(:id, :status)).to eq([["o1", "shipped"]])
      end

      it "leaves a plain subquery of the same model alone" do
        placed = BtOrder.where(status: "placed").select(:id)

        expect(BtOrder.where(id: placed).pluck(:id)).to eq(["o2"])
        expect(BtOrder.where.not(id: placed).pluck(:id)).to eq(["o1"])
      end

      # Rails builds these reads with its own conditions on the relation.
      it "keeps find, find_each and in_batches of the relation" do
        each = []
        old.find_each(batch_size: 1) { |record| each << record.status }
        batches = old.in_batches(of: 1).map { |batch| batch.pluck(:status) }

        expect([old.find(["o1"]).map(&:status), each, batches]).to eq([["placed"], ["placed"], [["placed"]]])
      end
    end

    describe ".as_of writes" do
      let(:current) do
        -> { BtOrder.order(:id).map { |r| r.attributes.values_at("id", "status", "n", "seen_at") } }
      end
      let(:refusal) { [ArgumentError, /as_of returns a read-only relation\. It does not accept /] }
      let(:now) { BtOrder.as_of(Time.now + 60) }

      before { BtOrder.where(id: "o1").update_all(n: 5) }

      row = {id: "o3", status: "new"}
      writers = {
        update_all: ->(r) { r.update_all(status: "x") },
        delete_all: ->(r) { r.delete_all },
        destroy_all: ->(r) { r.destroy_all },
        delete_by: ->(r) { r.delete_by(id: "o1") },
        destroy_by: ->(r) { r.destroy_by(id: "o1") },
        delete: ->(r) { r.delete("o1") },
        destroy: ->(r) { r.destroy("o1") },
        update: ->(r) { r.update("o1", status: "x") },
        update!: ->(r) { r.update!("o1", status: "x") },
        touch_all: ->(r) { r.touch_all(:seen_at) },
        update_counters: ->(r) { r.update_counters(n: 1) },
        increment_counter: ->(r) { r.increment_counter(:n, "o1") },
        decrement_counter: ->(r) { r.decrement_counter(:n, "o1") },
        reset_counters: ->(r) { r.reset_counters("o1", :items) },
        insert: ->(r) { r.insert(row) },
        insert!: ->(r) { r.insert!(row) },
        insert_all: ->(r) { r.insert_all([row]) },
        insert_all!: ->(r) { r.insert_all!([row]) },
        upsert: ->(r) { r.upsert({id: "o1", status: "x"}) },
        upsert_all: ->(r) { r.upsert_all([{id: "o1", status: "x"}]) },
        new: ->(r) { r.new(row) },
        build: ->(r) { r.build(row) },
        create: ->(r) { r.create(row) },
        create!: ->(r) { r.create!(row) },
        first_or_create: ->(r) { r.where(id: "o3").first_or_create(status: "new") },
        first_or_create!: ->(r) { r.where(id: "o3").first_or_create!(status: "new") },
        first_or_initialize: ->(r) { r.where(id: "o3").first_or_initialize },
        find_or_create_by: ->(r) { r.find_or_create_by(row) },
        find_or_create_by!: ->(r) { r.find_or_create_by!(row) },
        find_or_initialize_by: ->(r) { r.find_or_initialize_by(row) },
        create_or_find_by: ->(r) { r.create_or_find_by(row) },
        create_or_find_by!: ->(r) { r.create_or_find_by!(row) }
      }

      writers.each do |writer, call|
        it "#{writer} raises and keeps the current rows" do
          rows = current.call

          expect { call.call(now) }.to raise_error(*refusal)
          expect(current.call).to eq(rows)
        end
      end

      chains = {
        "where" => ->(r) { r.where(id: "o1").update_all(status: "x") },
        "in_batches.update_all" => ->(r) { r.in_batches.update_all(status: "x") },
        "in_batches.delete_all" => ->(r) { r.in_batches.delete_all },
        "merge into a plain relation" => ->(r) { BtOrder.where(id: "o1").merge(r).update_all(status: "x") },
        "merge of a plain relation" => ->(r) { r.merge(BtOrder.where(id: "o1")).update_all(status: "x") },
        "or" => ->(r) { r.where(id: "o1").or(r.where(id: "o2")).update_all(status: "x") },
        "unscope(:readonly)" => ->(r) { r.unscope(:readonly).delete_all },
        "unscope(:from)" => ->(r) { r.unscope(:from).delete_all },
        "scoping" => ->(r) { r.scoping { BtOrder.delete_all } },
        "a loaded relation" => ->(r) { r.load.delete_all },
        "dup, with update_all" => ->(r) { r.dup.update_all(status: "x") },
        "dup, with delete_all" => ->(r) { r.dup.delete_all },
        "where and dup" => ->(r) { r.where(id: "o1").dup.update_all(status: "x") }
      }

      chains.each do |chain, call|
        it "raises after #{chain} and keeps the current rows" do
          rows = current.call

          expect { call.call(now) }.to raise_error(*refusal)
          expect(current.call).to eq(rows)
        end
      end

      it "raises for a dup as a subquery and keeps the current rows" do
        rows = current.call

        expect { BtOrder.where(id: now.dup.select(:id)).delete_all }.to raise_error(ArgumentError, /does not work as a subquery/)
        expect(current.call).to eq(rows)
      end

      it "gives a dup that is independent" do
        relation = now
        expect(relation.dup.where!(id: "o1").map(&:id)).to eq(["o1"])
        expect(relation.map(&:id)).to contain_exactly("o1", "o2")
      end

      # The limit of the guard that docs/bitemporal.md states.
      it "does not stop create! or a counter in a scoping block" do
        now.scoping do
          BtOrder.create!(id: "o3", status: "new")
          BtOrder.increment_counter(:n, "o1")
        end

        expect(BtOrder.order(:id).pluck(:id, :n)).to eq([["o1", 6], ["o2", nil], ["o3", nil]])
      end

      it "cannot be joined to a plain relation with or" do
        expect { BtOrder.where(id: "o1").or(now) }.to raise_error(ArgumentError, /structurally compatible/)
        expect { now.or(BtOrder.where(id: "o1")) }.to raise_error(ArgumentError, /structurally compatible/)
      end

      record_writers = {
        "save" => ->(r) { r.save },
        "update" => ->(r) { r.update(status: "x") },
        "destroy" => ->(r) { r.destroy },
        "delete" => ->(r) { r.delete },
        "update_column" => ->(r) { r.update_column(:status, "x") },
        "touch" => ->(r) { r.touch(:seen_at) },
        "increment!" => ->(r) { r.increment!(:n) },
        "decrement!" => ->(r) { r.decrement!(:n) },
        "toggle!" => ->(r) { r.toggle!(:status) },
        "save of becomes" => ->(r) { r.becomes(BtOrder).save },
        "delete of becomes" => ->(r) { r.becomes(BtOrder).delete }
      }

      record_writers.each do |writer, call|
        it "#{writer} of a record raises and keeps the current rows" do
          rows = current.call
          record = BtOrder.as_of(Time.now + 60).unscope(:readonly).find("o1")

          expect { call.call(record) }.to raise_error(ActiveRecord::ReadOnlyRecord)
          expect(current.call).to eq(rows)
        end
      end

      it "reload reads the current row and keeps the record read-only" do
        record = BtOrder.as_of(BtOrder.history("o1").first["_ts_system"].to_i).find("o1")
        expect(record.status).to eq("placed")

        expect(record.reload.status).to eq("shipped")
        expect(record).to be_readonly
        expect { record.delete }.to raise_error(ActiveRecord::ReadOnlyRecord)
      end

      it "leaves the records of a plain relation writable" do
        BtOrder.as_of(Time.now + 60).to_a
        record = BtOrder.find("o1")
        record.increment!(:n)
        record.delete

        expect(BtOrder.where(id: "o1")).to be_empty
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

# Needs no daemon. The guard patches Rails classes while the adapter loads.
RSpec.describe NodeDB::Bitemporal, "load order" do
  it "loads in a process that has not loaded ActiveRecord::Relation" do
    script = 'require "active_record"; require "active_record/connection_adapters/nodedb_adapter"'

    expect(system(RbConfig.ruby, "-I#{File.expand_path("../lib", __dir__)}", "-e", script)).to be(true)
  end
end

# Needs no daemon. The module of the guard sits on every string condition.
RSpec.describe NodeDB::Bitemporal, "string conditions with other values" do
  let(:conn) { ActiveRecord::ConnectionAdapters::NodedbAdapter.new({adapter: "nodedb"}) }
  let(:model) do
    Class.new(ActiveRecord::Base) do
      def self.name = "BtPlain"
      self.table_name = "things"
    end
  end

  before { allow(model).to receive(:with_connection).and_yield(conn) }

  it "keeps the SQL of ? and named values" do
    sql = 'SELECT "things".* FROM "things" WHERE (a = 1 AND b IN (2, 3))'

    expect(model.where("a = ? AND b IN (?)", 1, [2, 3]).to_sql).to eq(sql)
    expect(model.where("a = :a AND b IN (:b)", a: 1, b: [2, 3]).to_sql).to eq(sql)
  end
end
