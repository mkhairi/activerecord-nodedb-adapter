require "spec_helper"

RSpec.describe NodeDB::KV, :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:name) { "test_kv_#{SecureRandom.hex(4)}" }
  let(:model) do
    tname = name
    Class.new(ActiveRecord::Base) do
      self.table_name = tname
      self.primary_key = :key
      include NodeDB::KV
    end
  end

  before { conn.create_collection(name, engine: :kv) }
  after { conn.drop_collection(name, if_exists: true) }

  it "kv_set overwrites an existing key" do
    model.kv_set("k1", "v1")
    model.kv_set("k1", "v2")

    expect(model.kv_get("k1")).to eq("v2")
  end

  it "kv_set ttl: expires a new key and an overwritten one" do
    model.kv_set("old", "v1")
    model.kv_set("old", "v2", ttl: 1)
    model.kv_set("new", "v1", ttl: 1)
    model.kv_set("kept", "v1")

    expect(model.kv_get("old")).to eq("v2")
    sleep 3
    expect([model.kv_get("old"), model.kv_get("new"), model.kv_get("kept")]).to eq([nil, nil, "v1"])
  end

  it "kv_set rejects a ttl that is not a positive integer" do
    expect { model.kv_set("k1", "v1", ttl: "1; DROP COLLECTION x") }.to raise_error(ArgumentError)
    expect { model.kv_set("k1", "v1", ttl: 0) }.to raise_error(ArgumentError, /positive/)
    expect(model.kv_get("k1")).to be_nil
  end

  it "kv_delete removes the key" do
    model.kv_set("k1", "v1")
    model.kv_delete("k1")

    expect(model.kv_get("k1")).to be_nil
  end
end
