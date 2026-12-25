require "uri"
require "pg"
require "nodedb"
require "active_record"
require "activerecord-nodedb-adapter"

module NodedbHelper
  # NODEDB_PASSWORD and NODEDB_NATIVE_PORT point the suite at another
  # daemon. The defaults read the local superuser file and port 6433.
  SUPERUSER_PASSWORD = ENV.fetch("NODEDB_PASSWORD") do
    File.read(File.expand_path("~/.local/share/nodedb/.superuser_password")).strip
  rescue
    nil
  end
  NATIVE_PORT = Integer(ENV.fetch("NODEDB_NATIVE_PORT", "6433"))
  # The bootstrapped database is named `default`. Both transports reject
  # an unknown database name, so the specs use the real name. Every spec already isolates itself with a
  # random-suffixed collection it drops afterwards, so a dedicated test
  # database buys nothing.
  NODEDB_URL = ENV.fetch("NODEDB_URL", "postgres://nodedb:#{SUPERUSER_PASSWORD}@localhost:6432/default")

  NODEDB_DATABASE = URI.parse(NODEDB_URL).path.delete_prefix("/")

  def self.connect!
    uri = URI.parse(NODEDB_URL)
    ActiveRecord::Base.establish_connection(
      adapter: "nodedb",
      host: uri.host,
      port: uri.port || 6432,
      database: NODEDB_DATABASE,
      username: uri.user,
      password: uri.password
    )
    ActiveRecord::Base.connection.verify!
  rescue ActiveRecord::ConnectionNotEstablished, StandardError => e
    warn "NodeDB not available (#{e.message}). Set NODEDB_URL or start Docker: " \
         "docker compose -f nodedb/docker-compose.yml up -d"
    false
  end

  def self.connected?
    ActiveRecord::Base.connection.active?
  rescue
    false
  end

  # Prefixes of collections specs create with random suffixes. Kept in
  # sync with SchemaDumper::SPEC_LEAK_PATTERNS (the dumper-side safety
  # net for the shared default database).
  SPEC_COLLECTION_PREFIXES = %w[
    bt_spec_ bt_dump_ cols_spec_ dequal_ kept_dump_ myapp_tmp_
    nv_native_ plain_dump_ test_adapter_ test_articles_ test_ia_
    test_kv_ test_metrics_ test_posts_ test_social_ test_tdef_
    txn_delete_ vquery_bypass_
  ].freeze

  # Spec prefixes that hold a KV collection and are not swept above.
  KV_PURGE_PREFIXES = (SPEC_COLLECTION_PREFIXES + %w[plugin_spec_ seq_spec_]).freeze

  # Drop collections leaked by earlier interrupted runs so they neither
  # accumulate nor collide with this run's fixtures.
  def self.sweep_leaked_collections!
    conn = ActiveRecord::Base.connection
    conn.execute_nodedb(NodeDB::SQL::Collection.show).each do |row|
      name = row["name"]
      next unless SPEC_COLLECTION_PREFIXES.any? { |p| name.start_with?(p) }

      begin
        # DROP COLLECTION leaves an ND array in place.
        if row["partition_strategy"] == "array"
          conn.drop_array(name, if_exists: true)
        else
          conn.drop_collection(name, if_exists: true)
        end
      rescue ActiveRecord::StatementInvalid
        nil
      end
    end
    purge_dropped_kv!(conn)
    sweep_leaked_databases!(conn)
  end

  # A soft-dropped KV collection keeps its memory charged until its
  # retention ends. Repeated runs then exhaust the KV budget and the
  # daemon rejects every KV write. PURGE releases the charge.
  def self.purge_dropped_kv!(conn)
    conn.select_rows("SELECT name FROM _system.dropped_collections WHERE engine_type = 'kv'").flatten.each do |name|
      next unless KV_PURGE_PREFIXES.any? { |p| name.start_with?(p) }

      conn.execute("DROP COLLECTION #{name} PURGE")
    end
  rescue ActiveRecord::StatementInvalid
    nil
  end

  # database_tasks_spec creates `ar_tasks_*` databases. A killed run
  # leaves them behind, so the suite sweep drops them by name.
  def self.sweep_leaked_databases!(conn)
    conn.select_rows("SHOW DATABASES").map(&:first).grep(/\Aar_tasks_/).each do |name|
      conn.execute("DROP DATABASE IF EXISTS #{conn.quote_column_name(name)} CASCADE")
    end
  end
end

# The server allows 120 logins a minute from one address, on both ports
# together, and it counts good logins too. Its limit is a token bucket: 120
# tokens, and one more each 0.5 s. A fast machine empties it. So each example
# waits, before it starts, until 30 tokens are left. That covers the example
# that logs in most (12) and the before(:all) and after(:all) hooks next to
# it. No connect waits, so timing specs keep their meaning.
module LoginPacing
  LOCK = Mutex.new
  @full_at = 0.0

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def self.count = LOCK.synchronize { @full_at = [@full_at, now].max + 0.5 }

  # 90 used tokens need 45 s to come back.
  def self.pause = sleep([@full_at - now - 45, 0].max)

  def new(...)
    LoginPacing.count
    super
  end
end
PG::Connection.singleton_class.prepend(LoginPacing)
NodeDB::Native::Connection.singleton_class.prepend(LoginPacing)
PG::Connection.prepend(Module.new { def reset = LoginPacing.count && super })

NODEDB_AVAILABLE = NodedbHelper.connect! != false

RSpec.configure do |config|
  config.before(:each) { LoginPacing.pause if NODEDB_AVAILABLE }

  config.before(:each, :integration) do
    skip "NodeDB not available" unless NODEDB_AVAILABLE
  end

  # Sweep both ends: before(:suite) clears leftovers from crashed runs,
  # after(:suite) leaves the shared database clean for the next dump.
  config.before(:suite) { NodedbHelper.sweep_leaked_collections! if NODEDB_AVAILABLE }
  config.after(:suite) { NodedbHelper.sweep_leaked_collections! if NODEDB_AVAILABLE }
end
