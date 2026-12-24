require "spec_helper"

# NodeDB has no advisory-lock primitives (upstream won't-fix on the
# pgwire surface), so the adapter implements the AR migration
# mutex application-level: a document_strict lock collection whose
# TEXT PRIMARY KEY makes acquisition an atomic INSERT.
RSpec.describe "collection-based advisory locks", :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:coll) { ActiveRecord::ConnectionAdapters::NodedbAdapter::ADVISORY_LOCKS_COLLECTION }
  let(:lock_id) { rand(1_000_000..9_999_999) }

  after do
    conn.execute("DELETE FROM #{coll} WHERE id = '#{lock_id}'")
  rescue
    nil
  end

  it "acquires and releases the lock" do
    expect(conn.get_advisory_lock(lock_id)).to be(true)
    row = conn.execute("SELECT id, owner FROM #{coll} WHERE id = '#{lock_id}'").first
    expect(row["id"]).to eq(lock_id.to_s)

    expect(conn.release_advisory_lock(lock_id)).to be(true)
    expect(conn.execute("SELECT id FROM #{coll} WHERE id = '#{lock_id}'").to_a).to be_empty
  end

  it "returns false when another owner holds the lock" do
    conn.get_advisory_lock(lock_id)
    conn.execute(
      "UPDATE #{coll} SET owner = 'someone-else' WHERE id = '#{lock_id}'"
    )
    expect(conn.get_advisory_lock(lock_id)).to be(false)
  end

  it "does not release a lock held by another owner" do
    conn.get_advisory_lock(lock_id)
    conn.execute("UPDATE #{coll} SET owner = 'someone-else' WHERE id = '#{lock_id}'")

    expect(conn.release_advisory_lock(lock_id)).to be(false)
    expect(conn.execute("SELECT id FROM #{coll} WHERE id = '#{lock_id}'").to_a).not_to be_empty
  end

  it "steals a stale lock older than the TTL" do
    conn.get_advisory_lock(lock_id)
    stale = (Time.now.to_i - 100_000).to_s
    conn.execute(
      "UPDATE #{coll} SET owner = 'crashed-process', acquired_at = '#{stale}' " \
      "WHERE id = '#{lock_id}'"
    )

    expect(conn.get_advisory_lock(lock_id)).to be(true)
    row = conn.execute("SELECT owner FROM #{coll} WHERE id = '#{lock_id}'").first
    expect(row["owner"]).not_to eq("crashed-process")
  end

  it "reacquires after release (full migrate/rollback cycle shape)" do
    expect(conn.get_advisory_lock(lock_id)).to be(true)
    expect(conn.release_advisory_lock(lock_id)).to be(true)
    expect(conn.get_advisory_lock(lock_id)).to be(true)
    expect(conn.release_advisory_lock(lock_id)).to be(true)
  end
end

# Block API modeled on the with_advisory_lock gem: guaranteed release,
# bounded waiting, reentrancy, introspection.
RSpec.describe "with_advisory_lock block API", :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:coll) { ActiveRecord::ConnectionAdapters::NodedbAdapter::ADVISORY_LOCKS_COLLECTION }
  let(:name) { "spec-lock-#{SecureRandom.hex(4)}" }

  after do
    conn.execute("DELETE FROM #{coll} WHERE id = #{conn.quote(name)}")
  rescue
    nil
  end

  def lock_row
    conn.execute("SELECT owner FROM #{coll} WHERE id = #{conn.quote(name)}").first
  end

  it "yields, returns the block value, and releases afterwards" do
    result = conn.with_advisory_lock(name) do
      expect(lock_row).not_to be_nil
      :done
    end
    expect(result).to eq(:done)
    expect(lock_row).to be_nil
  end

  it "releases the lock when the block raises" do
    expect {
      conn.with_advisory_lock(name) { raise "boom" }
    }.to raise_error("boom")
    expect(lock_row).to be_nil
  end

  it "returns false without yielding when held elsewhere (timeout 0)" do
    conn.with_advisory_lock(name) do
      conn.execute("UPDATE #{coll} SET owner = 'someone-else' WHERE id = #{conn.quote(name)}")
    end
    # owner now foreign; row still present
    yielded = false
    result = conn.with_advisory_lock(name, timeout_seconds: 0) { yielded = true }
    expect(result).to be(false)
    expect(yielded).to be(false)
  end

  it "waits up to timeout_seconds before giving up" do
    conn.get_advisory_lock_named(name)
    conn.execute("UPDATE #{coll} SET owner = 'someone-else' WHERE id = #{conn.quote(name)}")

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = conn.with_advisory_lock(name, timeout_seconds: 0.4) { :never }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    expect(result).to be(false)
    expect(elapsed).to be >= 0.4
  end

  it "is reentrant within the same thread and only releases at the outermost exit" do
    conn.with_advisory_lock(name) do
      inner = conn.with_advisory_lock(name) { :inner }
      expect(inner).to eq(:inner)
      expect(lock_row).not_to be_nil # inner exit must NOT release
    end
    expect(lock_row).to be_nil
  end

  def with_second_connection
    other = ActiveRecord::Base.connection_pool.checkout
    yield other
  ensure
    ActiveRecord::Base.connection_pool.checkin(other) if other
  end

  it "blocks another connection in the same thread" do
    with_second_connection do |other|
      conn.with_advisory_lock(name) do
        expect(other.with_advisory_lock(name, timeout_seconds: 0) { :both }).to be(false)
      end
      expect(other.with_advisory_lock(name, timeout_seconds: 0) { :free }).to eq(:free)
    end
  end

  it "is reentrant in another fiber of the same thread" do
    result = conn.with_advisory_lock(name) do
      Fiber.new { conn.with_advisory_lock(name, timeout_seconds: 0) { :nested } }.resume
    end

    expect(result).to eq(:nested)
    expect(lock_row).to be_nil
  end

  it "blocks another thread on the same connection" do
    conn.with_advisory_lock(name) do
      expect(Thread.new { conn.with_advisory_lock(name, timeout_seconds: 0) { :both } }.value).to be(false)
    end
  end

  it "keeps the lock of a second thread when the first one releases its own" do
    held = Queue.new
    go_on = Queue.new
    second = "#{name}-second"
    thread = nil

    conn.with_advisory_lock(name) do
      thread = Thread.new do
        conn.with_advisory_lock(second, timeout_seconds: 5) do
          held << true
          go_on.pop
          conn.with_advisory_lock(second, timeout_seconds: 0) { :nested }
        end
      end
      expect(held.pop(timeout: 10)).to be(true)
    end

    expect(lock_row).to be_nil
    expect(conn.advisory_lock_exists?(second)).to be(true)
    go_on << true
    expect(thread.value).to eq(:nested)
    expect(conn.advisory_lock_exists?(second)).to be(false)
  ensure
    go_on << true
    thread&.join(5) || thread&.kill
  end

  %i[reconnect! reset!].each do |restart|
    it "stays reentrant after #{restart} in the block, and releases at the end" do
      with_second_connection do |other|
        conn.with_advisory_lock(name) do
          conn.public_send(restart)
          expect(conn.with_advisory_lock(name, timeout_seconds: 0) { :nested }).to eq(:nested)
          expect(other.with_advisory_lock(name, timeout_seconds: 0) { :both }).to be(false)
        end
      end
      expect(lock_row).to be_nil
    end
  end

  it "keeps the lock when a forked child leaves the block" do
    conn.with_advisory_lock(name) do
      child = left = false
      begin
        catch(:left) do
          conn.with_advisory_lock("#{name}-inner") do
            pid = fork
            if pid
              Process.wait(pid)
              expect($?).to be_success # an error in the child gives status 1
            else
              child = true
              throw :left
            end
            expect(conn.advisory_lock_exists?("#{name}-inner")).to be(true)
          end
        end
        left = true
      ensure
        # The child must not go on into the rest of the suite.
        exit!(left ? 0 : 1) if child
      end
    end
    expect(lock_row).to be_nil
  end

  it "refuses to take a lock inside an open transaction" do
    error = ActiveRecord::ConnectionAdapters::Nodedb::AdvisoryLockInTransaction
    yielded = false

    conn.transaction do
      expect { conn.with_advisory_lock(name) { yielded = true } }.to raise_error(error, /#{name}/)
      expect { conn.with_advisory_lock!(name) { yielded = true } }.to raise_error(error)
      expect { conn.get_advisory_lock_named(name) }.to raise_error(error)
    end

    expect(yielded).to be(false)
    expect(conn.advisory_lock_exists?(name)).to be(false)
  end

  it "stays reentrant when the inner call is inside a transaction" do
    result = conn.with_advisory_lock(name) do
      conn.transaction { conn.with_advisory_lock(name) { :inner } }
    end

    expect(result).to eq(:inner)
    expect(lock_row).to be_nil
  end

  it "excludes a second connection while the holder has a transaction open" do
    held = Queue.new
    done = Queue.new
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |other|
        other.with_advisory_lock(name, timeout_seconds: 5) do
          other.transaction do
            other.execute("SELECT 1")
            held << true
            done.pop
          end
        end
      end
    rescue => e
      held << e
    end
    expect(held.pop(timeout: 10)).to be(true)

    expect(conn.with_advisory_lock(name, timeout_seconds: 0) { :never }).to be(false)
  ensure
    done << true
    holder&.join(5) || holder&.kill
  end

  it "refuses the numeric migrator call inside an open transaction" do
    error = ActiveRecord::ConnectionAdapters::Nodedb::AdvisoryLockInTransaction

    conn.transaction do
      expect { conn.get_advisory_lock(rand(1_000_000..9_999_999)) }.to raise_error(error)
    end
  end

  it "refuses a different lock inside a transaction and releases the held one" do
    error = ActiveRecord::ConnectionAdapters::Nodedb::AdvisoryLockInTransaction
    second = "#{name}-second"

    expect {
      conn.with_advisory_lock(name) do
        conn.transaction { conn.with_advisory_lock(second) { :never } }
      end
    }.to raise_error(error, /#{second}/)

    expect(conn.advisory_lock_exists?(name)).to be(false)
    expect(conn.advisory_lock_exists?(second)).to be(false)
    expect(conn.with_advisory_lock(name) { :ok }).to eq(:ok)
  end

  it "with_advisory_lock! raises FailedToAcquireLock when held elsewhere" do
    conn.get_advisory_lock_named(name)
    conn.execute("UPDATE #{coll} SET owner = 'someone-else' WHERE id = #{conn.quote(name)}")

    expect {
      conn.with_advisory_lock!(name, timeout_seconds: 0) { :never }
    }.to raise_error(ActiveRecord::ConnectionAdapters::Nodedb::FailedToAcquireLock, /#{name}/)
  end

  it "with_advisory_lock! returns the block value on success" do
    expect(conn.with_advisory_lock!(name) { 42 }).to eq(42)
  end

  # The lock collection is created on the first acquire. A fresh database
  # has none, so a check or a release must not query it.
  it "checks and releases before the lock collection exists, without creating it" do
    conn.execute("DROP COLLECTION #{coll} PURGE") if conn.collections.include?(coll)

    expect(conn.advisory_lock_exists?(name)).to be(false)
    expect(conn.release_advisory_lock(rand(1_000_000..9_999_999))).to be(true)
    expect(conn.collections).not_to include(coll)
  end

  it "advisory_lock_exists? reflects the row without acquiring" do
    expect(conn.advisory_lock_exists?(name)).to be(false)
    conn.with_advisory_lock(name) do
      expect(conn.advisory_lock_exists?(name)).to be(true)
    end
    expect(conn.advisory_lock_exists?(name)).to be(false)
  end

  it "namespaces lock keys with NODEDB_ADVISORY_LOCK_PREFIX" do
    original = ENV["NODEDB_ADVISORY_LOCK_PREFIX"]
    ENV["NODEDB_ADVISORY_LOCK_PREFIX"] = "myapp:"
    conn.with_advisory_lock(name) do
      row = conn.execute(
        "SELECT id FROM #{coll} WHERE id = #{conn.quote("myapp:#{name}")}"
      ).first
      expect(row).not_to be_nil
    end
  ensure
    ENV["NODEDB_ADVISORY_LOCK_PREFIX"] = original
    begin
      conn.execute("DELETE FROM #{coll} WHERE id = #{conn.quote("myapp:#{name}")}")
    rescue
      nil
    end
  end
end

RSpec.describe "advisory_locks config (no daemon)" do
  def locks_enabled?(**config)
    ActiveRecord::ConnectionAdapters::NodedbAdapter.new(
      {adapter: "nodedb", host: "127.0.0.1", database: "default"}.merge(config)
    ).advisory_locks_enabled?
  end

  it "turns the migrator lock off with advisory_locks: false" do
    expect(locks_enabled?).to be(true)
    expect(locks_enabled?(advisory_locks: false)).to be(false)
  end
end
