require "spec_helper"
require "socket"
require "securerandom"
require "active_record/connection_adapters/nodedb/database_tasks"

RSpec.describe ActiveRecord::ConnectionAdapters::Nodedb::DatabaseTasks do
  def config_for(name, transport:)
    uri = URI.parse(NodedbHelper::NODEDB_URL)
    hash = {adapter: "nodedb", host: uri.host, database: name, username: uri.user, password: uri.password}
    hash.merge!((transport == :native) ? {transport: "native", port: 6433} : {port: uri.port || 6432})
    ActiveRecord::DatabaseConfigurations::HashConfig.new("test", "primary", hash)
  end

  def drop_database(name)
    uri = URI.parse(NodedbHelper::NODEDB_URL)
    pg = PG.connect(host: uri.host, port: uri.port || 6432, dbname: NodedbHelper::NODEDB_DATABASE,
      user: uri.user, password: uri.password)
    pg.exec("DROP DATABASE IF EXISTS #{pg.quote_ident(name)}")
  ensure
    pg&.close
  end

  def native_up?
    Socket.tcp("localhost", 6433, connect_timeout: 1) { true }
  rescue
    false
  end

  %i[pg native].each do |transport|
    context "over #{transport}", :integration do
      let(:name) { "ar_tasks_#{transport}_#{SecureRandom.hex(4)}" }
      let(:db_config) { config_for(name, transport: transport) }

      before { skip "NodeDB native port 6433 unreachable" if transport == :native && !native_up? }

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
    end
  end

  it "skips db:drop" do
    tasks = described_class.new(config_for("myapp", transport: :pg))

    expect { tasks.drop }.to output(/db:drop skipped: the adapter does not drop databases/).to_stdout
  end
end
