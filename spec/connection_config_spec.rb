require "spec_helper"
require "socket"

RSpec.describe "NodeDB connection config (no daemon)" do
  let(:adapter_class) { ActiveRecord::ConnectionAdapters::NodedbAdapter }
  let(:base) { {adapter: "nodedb", host: "127.0.0.1", database: "default", username: "u", password: "p"} }

  around do |example|
    saved = %w[PGPORT PGSERVICE PGUSER PGHOST].to_h { |k| [k, ENV.delete(k)] }
    example.run
  ensure
    saved.each { |k, v| ENV[k] = v }
  end

  def port_for(**config)
    adapter_class.new(base.merge(config)).instance_variable_get(:@connection_parameters)[:port]
  end

  def dbconsole_port(**config)
    allow(adapter_class).to receive(:find_cmd_and_exec)
    adapter_class.dbconsole(ActiveRecord::DatabaseConfigurations::HashConfig.new("test", "primary", base.merge(config)))
    ENV["PGPORT"]
  end

  it "defaults the port per transport" do
    expect(port_for).to eq(6432)
    expect(port_for(transport: "native")).to eq(6433)
  end

  it "keeps a configured port, PGPORT and service" do
    expect(port_for(port: 7000)).to eq(7000)
    expect(port_for(service: "nodedb")).to be_nil
    ENV["PGPORT"] = "7001"
    expect(port_for).to be_nil
  end

  it "leaves the port to PGSERVICE" do
    ENV["PGSERVICE"] = "nodedb"
    expect(port_for).to be_nil
  end

  it "treats an empty PGPORT and an empty port as unset" do
    expect(port_for(port: "")).to eq(6432)
    ENV["PGPORT"] = ""
    expect(port_for).to eq(6432)
  end

  it "gives psql the pgwire port in dbconsole" do
    expect(dbconsole_port).to eq("6432")
  end

  it "replaces an empty PGPORT in dbconsole" do
    ENV["PGPORT"] = ""
    expect(dbconsole_port).to eq("6432")
  end

  it "gives psql a configured port in dbconsole" do
    expect(dbconsole_port(port: 7000)).to eq("7000")
  end

  it "passes both timeouts to the native client as seconds" do
    allow(NodeDB::Native::Connection).to receive(:connect).and_return(instance_double(NodeDB::Native::Connection))
    adapter_class.new(base.merge(transport: "native", connect_timeout: "3", read_timeout: 7)).send(:connect)
    adapter_class.new(base.merge(transport: "native", connect_timeout: 0)).send(:connect)

    expect(NodeDB::Native::Connection).to have_received(:connect)
      .with(hash_including(port: 6433, connect_timeout: 3.0, read_timeout: 7.0)).ordered
    expect(NodeDB::Native::Connection).to have_received(:connect)
      .with(hash_including(connect_timeout: nil, read_timeout: nil)).ordered
  end

  it "reads an empty timeout as no limit" do
    allow(NodeDB::Native::Connection).to receive(:connect).and_return(instance_double(NodeDB::Native::Connection))
    adapter_class.new(base.merge(transport: "native", connect_timeout: "")).send(:connect)

    expect(NodeDB::Native::Connection).to have_received(:connect).with(hash_including(connect_timeout: nil))
  end

  it "rejects a timeout that is not a number" do
    allow(NodeDB::Native::Connection).to receive(:connect)
    adapter = adapter_class.new(base.merge(transport: "native", connect_timeout: "abc"))

    expect { adapter.send(:connect) }.to raise_error(ArgumentError)
  end

  it "raises ConnectionNotEstablished when a native reconnect fails" do
    native = instance_double(NodeDB::Native::Connection, close: nil,
      connection_parameters: {host: "127.0.0.1", port: 6433, database: "default", username: "u"})
    allow(NodeDB::Native::Connection).to receive(:connect).and_raise(NodeDB::ConnectionError, "refused")
    adapter = adapter_class.new(base.merge(transport: "native"))
    adapter.instance_variable_set(:@raw_connection, ActiveRecord::ConnectionAdapters::Nodedb::NativePGCompat.new(native))

    expect { adapter.send(:reconnect) }.to raise_error(ActiveRecord::ConnectionNotEstablished, /refused/)
  end

  it "raises NoDatabaseError without a configured database name" do
    allow(NodeDB::Native::Connection).to receive(:connect)
      .and_raise(NodeDB::ConnectionError, "native auth failed: selected database does not exist")
    adapter = adapter_class.new(base.merge(transport: "native", database: nil))

    expect { adapter.send(:connect) }.to raise_error(ActiveRecord::NoDatabaseError, /the default database of the login/)
  end

  # Without `database:`, the server takes the user name as the database.
  it "raises NoDatabaseError with the pool when a pgwire login names a missing database" do
    [["default", "default"], [nil, "u"], ["postgres", "postgres"]].each do |database, missing|
      allow(PG).to receive(:connect).and_raise(PG::ConnectionBad, "FATAL:  database '#{missing}' does not exist\n")
      adapter = adapter_class.new(base.merge(database: database).compact)

      expect { adapter.send(:connect) }.to raise_error(ActiveRecord::NoDatabaseError) { |error|
        expect(error.connection_pool).to be(adapter.pool)
      }
    end
  end

  it "keeps the error of a bad login whose user name holds the text of a missing database" do
    user = "FATAL:  database 'x' does not exist"
    allow(PG).to receive(:connect)
      .and_raise(PG::ConnectionBad, "FATAL:  Password authentication failed for user \"#{user}\"\n")
    adapter = adapter_class.new(base.merge(username: user))

    expect { adapter.send(:connect) }.to raise_error(ActiveRecord::DatabaseConnectionError)
  end

  it "raises ConnectionNotEstablished when a native server never answers" do
    server = TCPServer.new("127.0.0.1", 0)
    adapter = adapter_class.new(base.merge(transport: "native", port: server.addr[1], connect_timeout: 0.3))

    expect { adapter.send(:connect) }.to raise_error(ActiveRecord::ConnectionNotEstablished, /timed out/)
  ensure
    server&.close
  end
end
