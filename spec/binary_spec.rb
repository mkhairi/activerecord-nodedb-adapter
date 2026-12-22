require "spec_helper"
require "securerandom"

# NodeDB stores the text of an inline '\\x...' literal, so the adapter writes
# X'...' instead. Every inline path must keep the bytes.
RSpec.describe "BYTEA columns" do
  let(:raw) { "a\\b\x00\xFF'c\\x41".b }

  it "quotes binary data as a hex literal" do
    data = ActiveModel::Type::Binary::Data.new("a\x00".b)

    expect(ActiveRecord::Base.connection.quote(data)).to eq("X'6100'")
  end

  describe "round trip", :integration do
    after(:all) { NodedbHelper.connect! if NODEDB_AVAILABLE }

    {
      "pgwire" => {},
      "pgwire without prepared statements" => {prepared_statements: false},
      "native" => {transport: "native", port: NodedbHelper::NATIVE_PORT}
    }.each do |label, overrides|
      %w[document_strict columnar kv].each do |engine|
        it "keeps the bytes in #{engine} over #{label}" do
          NodedbHelper.connect!
          config = ActiveRecord::Base.connection_db_config.configuration_hash
          ActiveRecord::Base.establish_connection(config.merge(overrides))
          conn = ActiveRecord::Base.connection
          name = "test_adapter_bin_#{SecureRandom.hex(4)}"
          conn.execute("CREATE COLLECTION #{name} (id TEXT PRIMARY KEY, bin BYTEA) WITH (engine='#{engine}')")
          model = Class.new(ActiveRecord::Base) do
            self.table_name = name
            def self.name = "TestBinary"
          end

          model.create!(id: "a", bin: raw)
          model.create!(id: "b", bin: "")
          model.insert_all([{id: "c", bin: "\\x41"}])
          expect(model.where(id: "b").pluck(:bin)).to eq(["".b])
          model.where(id: "b").update_all(bin: raw + "z")

          expect(model.order(:id).pluck(:bin)).to eq([raw, raw + "z", "\\x41".b])
          expect(model.where(bin: raw).pluck(:id)).to eq(["a"])
        ensure
          conn&.drop_collection(name, if_exists: true)
        end
      end
    end
  end
end
