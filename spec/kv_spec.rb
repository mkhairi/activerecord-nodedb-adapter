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
    model.kv_set("long", "v1")
    model.kv_set("long", "v2", ttl: 3600)

    # The 1-second keys can expire before a slow read, so only "long" shows
    # the overwritten value.
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    values = %w[old new kept long].map { |key| model.kv_get(key) }
    while values.compact.size > 2 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      sleep 0.5
      values = %w[old new kept long].map { |key| model.kv_get(key) }
    end
    expect(values).to eq([nil, nil, "v1", "v2"])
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

  # AR wraps create! in a transaction, and NodeDB rejects RETURNING on a KV
  # write inside one. The key is caller-supplied, so the adapter drops the
  # RETURNING clause there.
  it "create! writes a row on a model that declares its key" do
    model.create!(key: "k1", value: "v1")

    expect(model.kv_get("k1")).to eq("v1")
  end

  context "on a model that does not declare its key" do
    let(:plain_model) do
      tname = name
      Class.new(ActiveRecord::Base) do
        self.table_name = tname
        def self.name = "TestKvPlain"
      end
    end

    it "takes the key column as its primary key" do
      expect(plain_model.primary_key).to eq("key")
    end

    it "creates, finds, updates and destroys by key" do
      plain_model.create!(key: "k1", value: "v1")
      plain_model.find("k1").update!(value: "v2")
      expect(plain_model.find("k1").value).to eq("v2")

      plain_model.find("k1").destroy
      expect(plain_model.find_by(key: "k1")).to be_nil
    end
  end
end
