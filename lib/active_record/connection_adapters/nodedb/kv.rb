module NodeDB
  # Include in a model backed by a NodeDB KV collection.
  # KV collections use `key` as the primary key and `value` for the payload.
  #
  #   class Session < ApplicationRecord
  #     include NodeDB::KV
  #     self.primary_key = :key
  #   end
  #
  #   Session.kv_get("sess_abc")
  #   Session.kv_set("sess_abc", "token-xyz", ttl: 3600)
  #   Session.kv_delete("sess_abc")
  #
  # `kv_get`, `kv_exists?` and `kv_delete` apply the conditions of the scope
  # they are called on, and ignore its order. `kv_set` raises on a scope with
  # conditions.
  module KV
    extend ActiveSupport::Concern

    class_methods do
      # The KV helpers return plain values rather than model instances.
      def kv_get(key)
        row = NodeDB::KV.row(NodeDB::RowScope.check(all, :kv_get), key).limit(1)
        NodeDB::RowScope.select_all(row, "key, value").first&.fetch("value")
      end

      # NodeDB sets a TTL only at write time. A ttl in VALUES also applies
      # when the key exists; SET ttl is rejected on a (key, value) collection.
      # A write without ttl: clears an existing TTL. NodeDB stores a ttl of 0
      # or less as no expiry, so it is rejected here.
      # The upsert cannot check that an existing key belongs to the scope, so a
      # scope with conditions raises.
      def kv_set(key, value, ttl: nil)
        unless NodeDB::RowScope.check(all, :kv_set).where_clause.empty?
          raise ArgumentError, "kv_set cannot apply the conditions of the scope, and can overwrite a key " \
            "outside it. Use unscoped { ... }, or create! with the column that the scope filters on"
        end

        if ttl
          ttl = Integer(ttl)
          raise ArgumentError, "ttl must be a positive number of seconds, got #{ttl}" unless ttl.positive?
        end
        ttl_column, ttl_value = ttl ? [", ttl", ", #{ttl}"] : ["", ""]
        with_connection do |conn|
          conn.execute(
            "INSERT INTO #{quoted_table_name} (key, value#{ttl_column}) " \
            "VALUES (#{conn.quote(key)}, #{conn.quote(value)}#{ttl_value}) " \
            "ON CONFLICT (key) DO UPDATE SET value = #{conn.quote(value)}"
          )
        end
        value
      end

      # Returns the number of deleted rows, 0 or 1.
      def kv_delete(key)
        NodeDB::KV.row(NodeDB::RowScope.check(all, :kv_delete), key).delete_all
      end

      def kv_exists?(key)
        row = NodeDB::KV.row(NodeDB::RowScope.check(all, :kv_exists?), key).limit(1)
        NodeDB::RowScope.select_all(row, "key").any?
      end
    end

    def self.row(relation, key)
      NodeDB::RowScope.where_key(relation.unscope(:order), :key, key)
    end
  end
end
