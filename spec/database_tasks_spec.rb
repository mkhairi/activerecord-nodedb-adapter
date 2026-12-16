require "spec_helper"
require "socket"
require "securerandom"
require "active_record/connection_adapters/nodedb/database_tasks"

RSpec.describe ActiveRecord::ConnectionAdapters::Nodedb::DatabaseTasks do
  def config_for(name, transport:)
    uri = URI.parse(NodedbHelper::NODEDB_URL)
    hash = {adapter: "nodedb", host: uri.host, database: name, username: uri.user, password: uri.password}
    hash.merge!((transport == :native) ? {transport: "native", port: NodedbHelper::NATIVE_PORT} : {port: uri.port || 6432})
    ActiveRecord::DatabaseConfigurations::HashConfig.new("test", "primary", hash)
  end

  def drop_database(name)
    uri = URI.parse(NodedbHelper::NODEDB_URL)
    pg = PG.connect(host: uri.host, port: uri.port || 6432, dbname: NodedbHelper::NODEDB_DATABASE,
      user: uri.user, password: uri.password)
    # CASCADE: the purge spec leaves schema_migrations in the database.
    pg.exec("DROP DATABASE IF EXISTS #{pg.quote_ident(name)} CASCADE")
  ensure
    pg&.close
  end

  def native_up?
    Socket.tcp("localhost", NodedbHelper::NATIVE_PORT, connect_timeout: 1) { true }
  rescue
    false
  end

  %i[pg native].each do |transport|
    context "over #{transport}", :integration do
      let(:name) { "ar_tasks_#{transport}_#{SecureRandom.hex(4)}" }
      let(:db_config) { config_for(name, transport: transport) }

      before { skip "NodeDB native port #{NodedbHelper::NATIVE_PORT} unreachable" if transport == :native && !native_up? }

      after do
        NodedbHelper.connect!
        drop_database(name)
      end

      it "creates the database and connects to it" do
        expect { ActiveRecord::Tasks::DatabaseTasks.create(db_config) }
          .to output(/Created database '#{name}'/).to_stdout

        expect(ActiveRecord::Base.connection.select_value("SELECT current_database()")).to eq(name)
      end

      it "raises DatabaseAlreadyExists when the database exists" do
        described_class.new(db_config).create

        expect { described_class.new(db_config).create }
          .to raise_error(ActiveRecord::DatabaseAlreadyExists, /already exists/)
      end

      # Runs inside the spec's own database: SHOW COLLECTIONS lists only the
      # session's database, so the purge cannot reach `default`.
      it "purges collections and ND arrays, and keeps the schema_migrations collection" do
        tasks = described_class.new(db_config)
        tasks.create
        conn = ActiveRecord::Base.connection
        conn.pool.schema_migration.create_table
        conn.create_collection("purge_doc")
        conn.create_array("purge_arr", dims: {x: 0..9}, attrs: {v: :float64}, tile_extents: [5])
        # Guard: a build that ignores the requested name binds `default`,
        # and the purge would then drop the shared collections.
        expect(conn.select_value("SELECT current_database()")).to eq(name)

        tasks.purge

        expect(conn.collections).to contain_exactly("schema_migrations")
      end

      # Rails purges the test database while the development one is connected.
      it "purges the database of its config, not the connected one" do
        other = "#{name}_other"
        tasks = described_class.new(db_config)
        tasks.create
        ActiveRecord::Base.connection.create_collection("purge_me")
        other_config = config_for(other, transport: transport)
        described_class.new(other_config).create
        ActiveRecord::Base.connection.create_collection("keep_me")

        tasks.purge

        expect(ActiveRecord::Base.connection.select_value("SELECT current_database()")).to eq(name)
        expect(ActiveRecord::Base.connection.collections).to be_empty
        ActiveRecord::Base.establish_connection(other_config)
        expect(ActiveRecord::Base.connection.collections).to contain_exactly("keep_me")
      ensure
        NodedbHelper.connect!
        drop_database(other)
      end
    end
  end

  it "skips db:drop" do
    tasks = described_class.new(config_for("myapp", transport: :pg))

    expect { tasks.drop }.to output(/db:drop skipped: the adapter does not drop databases/).to_stdout
  end
end
