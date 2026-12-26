require "spec_helper"
require "securerandom"
require_relative "support/ranked_search"

# NodeDB operational SHOW commands surfaced as adapter helpers.
RSpec.describe ActiveRecord::ConnectionAdapters::NodedbAdapter, :integration do
  let(:conn) { ActiveRecord::Base.connection }

  describe "#show_stats" do
    it "returns server-level counter rows with name/value columns" do
      rows = conn.show_stats

      expect(rows).not_to be_empty
      first = rows.first
      expect(first.keys).to include("name", "value")
      expect(rows.map { |r| r["name"] }).to include("version")
    end
  end

  describe "#show_metrics" do
    it "returns extended counter rows" do
      rows = conn.show_metrics

      expect(rows).not_to be_empty
      expect(rows.first.keys).to include("name", "value")
    end
  end

  describe "#show_memory" do
    it "returns per-engine memory snapshot rows" do
      rows = conn.show_memory

      expect(rows).not_to be_empty
      first = rows.first
      expect(first.keys).to include("engine", "allocated_bytes", "limit_bytes")
    end
  end

  describe "#show_roles" do
    it "returns Array<Hash> (possibly empty)" do
      expect(conn.show_roles).to be_an(Array)
    end
  end

  describe "#show_tenant" do
    it "returns the default tenant row when looked up by id 0" do
      row = conn.show_tenant(0)

      expect(row).not_to be_nil
      expect(row["tenant_id"].to_i).to eq(0)
    end
  end

  describe "#show_tenants" do
    it "raises when no tenant has the name" do
      expect { conn.show_tenants("nonexistent_xyz_filter") }
        .to raise_error(ActiveRecord::StatementInvalid, /not found/)
    end

    it "rejects filters with characters outside the safe identifier set" do
      expect { conn.show_tenants("evil'; DROP COLLECTION articles --") }
        .to raise_error(ArgumentError, /outside the safe set/)
    end

    it "raises for a nil or blank name" do
      expect { conn.show_tenants(nil) }.to raise_error(ArgumentError, /outside the safe set/)
      expect { conn.show_tenants("") }.to raise_error(ArgumentError, /outside the safe set/)
    end

    %w[pg native].each do |transport|
      context "over #{transport}" do
        include_context "native transport" if transport == "native"

        let(:tenant) { "ops_tenant_#{SecureRandom.hex(4)}" }

        before { conn.execute("CREATE TENANT #{tenant}") }
        after { conn.execute("DROP TENANT IF EXISTS #{tenant}") }

        it "lists every tenant without a name" do
          expect(conn.send(:native_transport?)).to be(transport == "native")
          rows = conn.show_tenants

          expect(rows.map { |r| r["tenant_id"].to_i }).to include(0)
          expect(rows.map { |r| r["name"] }).to include(tenant)
        end

        it "returns only the tenant of the given name, in any case" do
          expect(conn.show_tenants(tenant).map { |r| r["name"] }).to eq([tenant])
          expect(conn.show_tenants(tenant.upcase).map { |r| r["name"] }).to eq([tenant])
        end

        it "takes the String \"all\" as a name and the Symbol :all as no name" do
          expect { conn.show_tenants("all") }.to raise_error(ActiveRecord::StatementInvalid, /not found/)
          expect(conn.show_tenants(:all).map { |r| r["name"] }).to include(tenant)
        end
      end
    end
  end

  describe "#show_tenant" do
    it "rejects String names with characters outside the safe identifier set" do
      expect { conn.show_tenant("evil; DROP COLLECTION articles") }
        .to raise_error(ArgumentError, /outside the safe set/)
    end

    it "rejects empty strings" do
      expect { conn.show_tenant("") }.to raise_error(ArgumentError)
    end
  end

  describe "#set_tenant" do
    it "accepts DEFAULT and integer id forms without raising" do
      expect { conn.set_tenant(:default) }.not_to raise_error
      expect { conn.set_tenant(0) }.not_to raise_error
    end
  end
end
