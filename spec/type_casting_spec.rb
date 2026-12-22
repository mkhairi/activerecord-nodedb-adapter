require "spec_helper"
require "timeout"
require "active_record/connection_adapters/nodedb_adapter"

RSpec.describe "NodeDB type casting (no daemon)" do
  let(:conn) { ActiveRecord::Base.connection }
  let(:adapter_class) { ActiveRecord::ConnectionAdapters::NodedbAdapter }

  def reflect(rows)
    allow(conn).to receive(:query).with("DESCRIBE things", "SCHEMA").and_return(rows)
    conn.send(:reload_type_map)
    conn.columns("things").to_h { |c| [c.name, c] }
  end

  describe "attribute type registration" do
    it "registers :vector for attributes" do
      expect(ActiveRecord::Type.lookup(:vector, adapter: :nodedb))
        .to be_a(ActiveRecord::ConnectionAdapters::Nodedb::Type::Vector)
    end

    it "registers :geometry for attributes" do
      expect(ActiveRecord::Type.lookup(:geometry, adapter: :nodedb))
        .to be_a(ActiveRecord::ConnectionAdapters::Nodedb::Type::Geometry)
    end

    it "lets a model declare the README attribute" do
      expect {
        Class.new(ActiveRecord::Base) do
          def self.name = "DeclVector"
          self.table_name = "things"
          attribute :embedding, :vector
        end
      }.not_to raise_error
    end
  end

  describe "column reflection" do
    it "reflects a VECTOR column as :vector" do
      cols = reflect([["id", "TEXT PRIMARY KEY", "false"], ["emb", "VECTOR(3)", "true"], ["n", "INTEGER", "true"]])

      expect(cols["emb"].type).to eq(:vector)
      expect(cols["emb"].sql_type).to eq("VECTOR(3)")
      expect(cols["n"].type).to eq(:integer)
    end

    it "reflects a GEOMETRY column as :geometry" do
      cols = reflect([["id", "TEXT PRIMARY KEY", "false"], ["geom", "GEOMETRY", "true"]])

      expect(cols["geom"].type).to eq(:geometry)
    end

    it "casts a reflected vector from every rendering" do
      reflect([["id", "TEXT PRIMARY KEY", "false"], ["emb", "VECTOR(3)", "true"]])
      t = conn.send(:type_map).lookup(adapter_class::VECTOR_OID, -1, "VECTOR(3)")

      expect(t.dim).to eq(3)
      ["[0.5,1.5]", '["0.5","1.5"]', "{0.5,1.5}"].each do |s|
        expect(t.deserialize(s)).to eq([0.5, 1.5])
      end
    end
  end

  describe "DEFAULT reflection" do
    def default_of(type, nullable = "true")
      col = reflect([["id", "TEXT PRIMARY KEY", "false"], ["v", type, nullable]])["v"]
      # The value a model gets. ActiveRecord 8.1.4+ keeps Column#default as the raw string.
      [col.send(:cast_type).deserialize(col.default), col.default_function]
    end

    {
      "TEXT DEFAULT 'hey'" => "hey",
      "TEXT DEFAULT 'it''s'" => "it's",
      "TEXT DEFAULT ''" => "",
      "TEXT DEFAULT 'NOT NULL'" => "NOT NULL",
      "TEXT DEFAULT 'a''b DEFAULT c'" => "a'b DEFAULT c",
      "TEXT DEFAULT 'a'::text" => "a",
      "TEXT NOT NULL DEFAULT 'a'" => "a",
      "TEXT DEFAULT 'x' NOT NULL" => "x",
      "INT DEFAULT -7" => -7,
      "INT DEFAULT (7)" => 7,
      "FLOAT DEFAULT 1e3" => 1000.0,
      "BOOLEAN DEFAULT FALSE" => false,
      "TIMESTAMP DEFAULT '2020-01-01 00:00:00'" => Time.utc(2020, 1, 1)
    }.each do |type, value|
      it "reads the literal in #{type}" do
        expect(default_of(type)).to eq([value, nil])
      end
    end

    ["now()", "CURRENT_TIMESTAMP", "1 + 2", "nextval('t_v_seq')", "upper('x')"].each do |expr|
      it "reports #{expr} as a function default" do
        expect(default_of("BIGINT DEFAULT #{expr}")).to eq([nil, expr])
      end
    end

    it "reads an unbalanced quote string in linear time" do
      type = "TEXT DEFAULT '" + "''" * 5_000 + " x"
      expect(Timeout.timeout(5) { default_of(type) }).to eq([nil, nil])
    end

    it "reports no default for DEFAULT NULL or a bare type" do
      expect(default_of("TEXT DEFAULT NULL")).to eq([nil, nil])
      expect(default_of("TEXT NOT NULL", "false")).to eq([nil, nil])
    end
  end

  describe "Nodedb::Type::Json" do
    let(:json) { ActiveRecord::ConnectionAdapters::Nodedb::Type::Json.new }

    it "detects in-place edits" do
      raw = '{"a": 1}'
      v = json.deserialize(raw)
      v["b"] = 2

      expect(json.changed_in_place?(raw, v)).to be(true)
    end

    it "keeps unparseable stored text" do
      expect(json.deserialize("not json")).to eq("not json")
    end

    it "parses an assigned JSON string" do
      expect(json.cast('{"x":1}')).to eq({"x" => 1})
    end

    it "encodes a plain String on write" do
      expect(json.serialize("hello")).to eq("\"hello\"")
    end
  end
end
