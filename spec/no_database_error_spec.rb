require "spec_helper"
require "socket"
require "securerandom"

# The server limits logins per minute. A separate adapter leaves the shared
# connection open, so the next example does not log in again.
RSpec.describe ActiveRecord::NoDatabaseError, :integration do
  def config_for(database, transport:, **login)
    uri = URI.parse(NodedbHelper::NODEDB_URL)
    port = (transport == :native) ? {transport: "native", port: NodedbHelper::NATIVE_PORT} : {port: uri.port || 6432}
    {adapter: "nodedb", host: uri.host, database: database, username: uri.user, password: uri.password, **port, **login}
  end

  def native_up?
    Socket.tcp("localhost", NodedbHelper::NATIVE_PORT, connect_timeout: 1) { true }
  rescue
    false
  end

  # Rails raises another error for both when NodeDB refuses the login.
  it "is raised over pgwire without a database: key, and for postgres" do
    saved = ENV.delete("PGDATABASE") # libpq reads it when the config has no name.
    {nil => /the default database of the login/, "postgres" => /postgres/}.each do |database, message|
      config = config_for(database, transport: :pg).compact
      conn = ActiveRecord::ConnectionAdapters::NodedbAdapter.new(config)

      expect { conn.select_value("SELECT 1") }.to raise_error(described_class, message) { |error|
        expect(error.connection_pool).to be(conn.pool)
      }
      expect(ActiveRecord::ConnectionAdapters::NodedbAdapter.database_exists?(config)).to be(false)
    end
  ensure
    ENV["PGDATABASE"] = saved
  end

  %i[pg native].each do |transport|
    context "over #{transport}" do
      let(:missing) { "no_db_#{SecureRandom.hex(4)}" }

      before { skip "NodeDB native port #{NodedbHelper::NATIVE_PORT} unreachable" if transport == :native && !native_up? }

      def adapter(...)
        ActiveRecord::ConnectionAdapters::NodedbAdapter.new(config_for(...))
      end

      it "is raised with the name and the pool when the database is missing" do
        conn = adapter(missing, transport: transport)

        expect { conn.select_value("SELECT 1") }.to raise_error(described_class, /#{missing}/) { |error|
          expect(error.connection_pool).to be(conn.pool)
        }
        expect { conn.table_exists?("any") }.to raise_error(described_class)
      end

      it "reports the missing database through database_exists?" do
        config = config_for(missing, transport: transport)

        expect(ActiveRecord::ConnectionAdapters::NodedbAdapter.database_exists?(config)).to be(false)
      end

      it "is not raised for a bad password" do
        conn = adapter("default", transport: transport, password: "wrong")

        expect { conn.select_value("SELECT 1") }.to raise_error(ActiveRecord::ConnectionNotEstablished)
      end

      # The connected database exists, so Rails must not offer to create it.
      it "is not raised for DROP DATABASE on a missing name" do
        conn = adapter("default", transport: transport)

        expect { conn.execute("DROP DATABASE #{missing}") }
          .to raise_error(an_instance_of(ActiveRecord::StatementInvalid).and(having_attributes(message: /#{missing}/)))
      ensure
        conn&.disconnect!
      end

      it "lets the protected-environment check pass when the database is missing" do
        configurations = ActiveRecord::Base.configurations
        ActiveRecord::Base.configurations = {"test" => config_for(missing, transport: transport)}

        expect { ActiveRecord::Tasks::DatabaseTasks.check_protected_environments!("test") }.not_to raise_error
      ensure
        ActiveRecord::Base.configurations = configurations
      end
    end
  end
end
