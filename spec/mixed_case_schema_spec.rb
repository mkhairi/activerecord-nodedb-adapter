require "spec_helper"
require "securerandom"
require_relative "support/ranked_search"

# A DESCRIBE with a bare name reads the lower-case name. ActiveRecord quotes
# the name in its own queries, so the schema read must quote it too.
RSpec.describe "a collection with upper-case letters in its name", :integration do
  shared_examples "mixed-case schema" do
    let(:conn) { ActiveRecord::Base.connection }
    let(:suffix) { SecureRandom.hex(4) }
    let(:name) { "TestMixed#{suffix}" }
    let(:quoted) { conn.quote_table_name(name) }

    after { conn.execute("DROP COLLECTION IF EXISTS #{quoted} PURGE") }

    def model(table = name)
      Class.new(ActiveRecord::Base) do
        self.table_name = table
        def self.name = "TestMixedModel"
        yield self if block_given?
      end
    end

    def strict(table, columns = "id TEXT PRIMARY KEY, body TEXT")
      conn.execute("CREATE COLLECTION #{table} (#{columns}) WITH (engine='document_strict')")
    end

    it "loads its own columns and primary key, beside a lower-case collection" do
      strict(quoted)
      strict(name.downcase, "id TEXT PRIMARY KEY, other TEXT")

      expect([model.column_names, model.primary_key]).to eq([%w[id body], "id"])
    ensure
      conn.execute("DROP COLLECTION IF EXISTS #{name.downcase} PURGE")
    end

    it "creates, finds, updates and filters records" do
      strict(quoted)
      docs = model

      docs.create!(id: "a", body: "one")
      docs.find("a").update!(body: "two")
      docs.transaction { docs.create!(id: "b", body: "three") }
      docs.transaction { conn.insert("INSERT INTO #{quoted} (id, body) VALUES ('c', 'four')") }

      expect(docs.find("a").body).to eq("two")
      expect(docs.where(body: "three").ids).to eq(["b"])
      expect(docs.find("c").body).to eq("four")
    end

    it "saves a declared attribute of a schemaless collection" do
      conn.execute("CREATE COLLECTION #{quoted}")
      docs = model { |m| m.attribute :title, :string }

      docs.create!(id: "a", title: "one")
      docs.find("a").update!(title: "two")

      expect(docs.find("a").title).to eq("two")
    end

    it "serves a KV model" do
      conn.execute("CREATE COLLECTION #{quoted} (key TEXT PRIMARY KEY, value TEXT) WITH (engine='kv')")
      entries = model { |m| m.include(NodeDB::KV) }

      expect(entries.primary_key).to eq("key")
      entries.create!(key: "k", value: "one")
      entries.find("k").update!(value: "two")
      expect([entries.kv_get("k"), entries.where(key: "k").pluck(:value)]).to eq(["two", ["two"]])
    end

    it "data_source_exists? takes the name as it is written, in a transaction too" do
      strict(quoted)
      strict("test_adapter_case_#{suffix}")
      other = "Test_adapter_case_#{suffix}"

      expect([conn.data_source_exists?(name), conn.data_source_exists?(other)]).to eq([true, false])
      conn.transaction do
        expect(conn.table_exists?(other)).to be(false)
        expect(conn.table_exists?(name.to_sym)).to be(true)
      end
      expect { conn.primary_key(other) }.to raise_error(ActiveRecord::StatementInvalid, /not found/)
    ensure
      conn.drop_collection("test_adapter_case_#{suffix}", if_exists: true)
    end

    it "answers false for a blank name, and an abstract class keeps its defaults" do
      stub_const("TestAppRecord", Class.new(ActiveRecord::Base) { self.abstract_class = true })
      app_model = stub_const("TestAppModel", Class.new(TestAppRecord) { self.table_name = "test_adapter_app" })

      [nil, ""].each do |blank|
        expect([conn.data_source_exists?(blank), conn.table_exists?(blank)]).to all(be_falsey)
        expect(conn.schema_cache.data_source_exists?(blank)).to be_falsey
      end
      expect([TestAppRecord.primary_key, TestAppRecord.table_exists?]).to match(["id", be_falsey])
      strict("test_adapter_app")
      expect([app_model.primary_key, app_model.column_names]).to eq(["id", %w[id body]])
    ensure
      conn.drop_collection("test_adapter_app", if_exists: true)
    end

    it "a raw INSERT with a bare name in upper-case letters works, in and out of a transaction" do
      table = "test_adapter_raw_#{suffix}"
      strict(table)

      conn.insert("INSERT INTO #{table.capitalize} (id) VALUES ('a')")
      conn.transaction { conn.insert("INSERT INTO #{table.capitalize} (id) VALUES ('b')") }

      expect(conn.select_values("SELECT id FROM #{table} ORDER BY id")).to eq(%w[a b])
    ensure
      conn.drop_collection(table, if_exists: true)
    end
  end

  context "over pgwire" do
    include_examples "mixed-case schema"
  end

  context "over native" do
    include_context "native transport"
    include_examples "mixed-case schema"
  end
end

RSpec.describe "the table name of an INSERT" do
  def table_ref(sql)
    require "active_record/connection_adapters/nodedb_adapter"
    ActiveRecord::ConnectionAdapters::NodedbAdapter.allocate.send(:extract_table_ref_from_insert_sql, sql)
  end

  {
    "INSERT INTO Low_x (id) VALUES (1)" => "low_x",
    "insert into Low_x(id) VALUES (1)" => "low_x",
    "INSERT INTO\nLow_x\n  (id) VALUES (1)" => "low_x",
    "INSERT INTO Low_x SELECT \"id\" FROM t" => "low_x",
    "INSERT INTO \"Mix_x\" (\"id\") VALUES (1)" => "Mix_x",
    "INSERT INTO\n\"Mix_x\" (id) VALUES (1)" => "Mix_x",
    "INSERT INTO public.\"Notes\" (id) VALUES (1)" => "public.Notes",
    "INSERT INTO \"My Table\" (id) VALUES (1)" => "My Table",
    # Rails reads one whitespace character after INTO.
    "INSERT INTO \n Low_x (id) VALUES (1)" => nil,
    "/* load into  staging */ INSERT INTO \"Notes\" (\"id\") VALUES (1)" => "Notes",
    "SELECT \"Id\" FROM t" => nil
  }.each do |sql, ref|
    it "is #{ref.inspect} in #{sql.inspect}" do
      expect(table_ref(sql)).to eq(ref)
    end
  end
end
