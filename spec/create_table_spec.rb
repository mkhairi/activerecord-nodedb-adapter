require "spec_helper"
require "socket"
require "securerandom"

# create_table without engine: runs AR's stock CREATE TABLE. NodeDB
# rejects the stock `character varying` and `timestamp(6)` spellings.
RSpec.describe "create_table without engine:" do
  let(:conn) { ActiveRecord::Base.connection }

  def create_table_sql(&block)
    statements = []
    allow(conn).to receive(:execute) { |sql, *| statements << sql }
    conn.create_table("things", &block)
    statements
  end

  it "spells string as varchar and leaves the timestamp precision off" do
    sql = create_table_sql do |t|
      t.string :name
      t.string :code, limit: 20
      t.timestamps
    end

    expect(sql).to eq([
      'CREATE TABLE "things" ("id" bigserial primary key, "name" varchar, "code" varchar(20), ' \
      '"created_at" timestamp NOT NULL, "updated_at" timestamp NOT NULL)'
    ])
  end

  it "drops an explicit timestamp precision and keeps a decimal one" do
    sql = create_table_sql do |t|
      t.datetime :at, precision: 3
      t.decimal :amount, precision: 10, scale: 2
    end

    expect(sql.first).to include('"at" timestamp,', '"amount" decimal(10,2)')
  end

  it "leaves the stock PostgreSQL adapter's string type alone" do
    expect(ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.native_database_types[:string])
      .to eq(name: "character varying")
  end

  def native_up?
    Socket.tcp("localhost", NodedbHelper::NATIVE_PORT, connect_timeout: 1) { true }
  rescue
    false
  end

  %i[pg native].each do |transport|
    context "over #{transport}", :integration do
      let(:name) { "test_adapter_ct_#{SecureRandom.hex(4)}" }

      before do
        next unless transport == :native

        skip "NodeDB native port #{NodedbHelper::NATIVE_PORT} unreachable" unless native_up?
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

      # Restore the shared pgwire connection for the rest of the suite.
      after { NodedbHelper.connect! if transport == :native }

      it "creates the table, and a model row round-trips" do
        conn.create_table(name) do |t|
          t.string :title
          t.string :code, limit: 20
          t.timestamps
        end
        model = Class.new(ActiveRecord::Base)
        model.table_name = name
        stub_const("CreateTableThing", model)
        at = Time.utc(2026, 12, 14, 10, 0, 0, 123456)

        id = model.create!(title: "hello", code: "c1", created_at: at, updated_at: at).id
        read = model.find(id)

        expect(id).to be_a(Integer)
        expect(read.attributes.slice("title", "code")).to eq("title" => "hello", "code" => "c1")
        expect(read.created_at).to eq(at)
      ensure
        conn.drop_collection(name, if_exists: true)
      end
    end
  end
end
