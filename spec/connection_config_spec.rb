require "spec_helper"
require "socket"

RSpec.describe "NodeDB connection config (no daemon)" do
  let(:adapter_class) { ActiveRecord::ConnectionAdapters::NodedbAdapter }
  let(:base) { {adapter: "nodedb", host: "127.0.0.1", database: "default", username: "u", password: "p"} }

  around do |example|
    original = ENV.delete("PGPORT")
    example.run
  ensure
    ENV["PGPORT"] = original
  end

  def port_for(**config)
    adapter_class.new(base.merge(config)).instance_variable_get(:@connection_parameters)[:port]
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

  it "gives psql the pgwire port in dbconsole" do
    allow(adapter_class).to receive(:find_cmd_and_exec)
    adapter_class.dbconsole(ActiveRecord::DatabaseConfigurations::HashConfig.new("test", "primary", base))
    expect(ENV["PGPORT"]).to eq("6432")
  ensure
    %w[PGUSER PGHOST].each { |k| ENV.delete(k) }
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

  it "raises ConnectionNotEstablished when a native server never answers" do
    server = TCPServer.new("127.0.0.1", 0)
    adapter = adapter_class.new(base.merge(transport: "native", port: server.addr[1], connect_timeout: 0.3))

    expect { adapter.send(:connect) }.to raise_error(ActiveRecord::ConnectionNotEstablished, /timed out/)
  ensure
    server&.close
  end
end
