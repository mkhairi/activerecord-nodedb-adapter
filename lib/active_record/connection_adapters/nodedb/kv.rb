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
  module KV
    extend ActiveSupport::Concern

    class_methods do
      # The KV helpers build raw `WHERE key = …` predicates and return plain
      # values rather than model instances.
      def kv_get(key)
        rows = connection.select_all(
          "SELECT key, value FROM #{quoted_table_name} WHERE key = #{connection.quote(key)} LIMIT 1"
        )
        rows.first&.fetch("value")
      end

      # NodeDB sets a TTL only at write time. A ttl in VALUES also applies
      # when the key exists; SET ttl is rejected on a (key, value) collection.
      # A write without ttl: clears an existing TTL. NodeDB stores a ttl of 0
      # or less as no expiry, so it is rejected here.
      def kv_set(key, value, ttl: nil)
        if ttl
          ttl = Integer(ttl)
          raise ArgumentError, "ttl must be a positive number of seconds, got #{ttl}" unless ttl.positive?
        end
        ttl_column, ttl_value = ttl ? [", ttl", ", #{ttl}"] : ["", ""]
        connection.execute(
          "INSERT INTO #{quoted_table_name} (key, value#{ttl_column}) " \
          "VALUES (#{connection.quote(key)}, #{connection.quote(value)}#{ttl_value}) " \
          "ON CONFLICT (key) DO UPDATE SET value = #{connection.quote(value)}"
        )
        value
      end

      def kv_delete(key)
        connection.execute(
          "DELETE FROM #{quoted_table_name} WHERE key = #{connection.quote(key)}"
        )
      end

      def kv_exists?(key)
        rows = connection.select_all(
          "SELECT key FROM #{quoted_table_name} WHERE key = #{connection.quote(key)} LIMIT 1"
        )
        rows.any?
      end
    end
  end
end
