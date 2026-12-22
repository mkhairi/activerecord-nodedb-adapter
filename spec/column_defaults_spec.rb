require "spec_helper"
require "securerandom"

# Rails' `load_defaults 7.0` and later set partial_inserts to false. An INSERT
# then names every column, so a DEFAULT that AR does not know is sent as NULL.
RSpec.describe "column defaults on create!", :integration do
  after(:all) { NodedbHelper.connect! if NODEDB_AVAILABLE }

  {pgwire: {}, native: {transport: "native", port: NodedbHelper::NATIVE_PORT}}.each do |transport, overrides|
    [true, false].each do |partial|
      %w[document_strict columnar].each do |engine|
        it "applies them on #{engine} over #{transport} with partial_inserts=#{partial}" do
          NodedbHelper.connect!
          config = ActiveRecord::Base.connection_db_config.configuration_hash
          ActiveRecord::Base.establish_connection(config.merge(overrides))
          conn = ActiveRecord::Base.connection
          name = "test_adapter_def_#{SecureRandom.hex(4)}"
          conn.execute("CREATE COLLECTION #{name} (id TEXT PRIMARY KEY, s TEXT DEFAULT 'it''s', " \
            "n INT NOT NULL DEFAULT 7, u TEXT DEFAULT gen_random_uuid()) WITH (engine='#{engine}')")
          model = Class.new(ActiveRecord::Base) do
            self.table_name = name
            self.partial_inserts = partial
            def self.name = "TestColumnDefault"
          end

          expect(model.new).to have_attributes(s: "it's", n: 7, u: nil)
          record = model.create!(id: "a")
          stored = model.find("a")
          expect(stored).to have_attributes(s: "it's", n: 7, u: a_string_matching(/\A\h{8}-/))
          # A columnar write returns no row inside AR's transaction.
          expect(record.u).to eq((engine == "columnar") ? nil : stored.u)
          expect(record.reload.u).to eq(stored.u)

          model.create!(id: "b", s: nil, u: "mine")
          expect(model.find("b")).to have_attributes(s: nil, u: "mine")
        ensure
          conn&.drop_collection(name, if_exists: true)
        end
      end
    end
  end
end
