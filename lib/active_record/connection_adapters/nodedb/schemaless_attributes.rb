module NodeDB
  # A schemaless collection reports only `id` to DESCRIBE, so ActiveRecord
  # treats every other declared attribute as virtual and leaves it out of
  # INSERT and UPDATE. On such a collection, write each declared attribute
  # that is not a column. Other collections keep stock behaviour (#237).
  module SchemalessAttributes
    extend ActiveSupport::Concern

    class_methods do
      # Memoized per class: one DESCRIBE on the first save. An error from
      # DESCRIBE raises rather than caching false.
      def nodedb_schemaless?
        return @nodedb_schemaless unless @nodedb_schemaless.nil?

        @nodedb_schemaless = with_connection do |c|
          c.respond_to?(:schemaless_collection?) && c.schemaless_collection?(table_name)
        end
      end

      # Memoized like the above, for a search that depends on the engine. A nil
      # answer is not kept, so a later call asks again.
      def nodedb_vector_engine? # :nodoc:
        return @nodedb_vector_engine unless @nodedb_vector_engine.nil?

        @nodedb_vector_engine = with_connection { |c| c.vector_collection?(table_name) }
      end

      protected

      # Same hook ActiveRecord::Timestamp uses, so a reset reaches STI
      # subclasses too.
      def reload_schema_from_cache(recursive = true)
        @nodedb_schemaless = @nodedb_vector_engine = nil
        super
      end
    end

    private

    def attributes_for_create(attribute_names)
      super | schemaless_attribute_names(attribute_names)
    end

    def attributes_for_update(attribute_names)
      super | schemaless_attribute_names(attribute_names).reject do |name|
        self.class.readonly_attribute?(name) || self.class.counter_cache_column?(name)
      end
    end

    # Declared attributes only: a `select` alias or a field read from the
    # document without a declaration is never written.
    def schemaless_attribute_names(attribute_names)
      return [] unless self.class.nodedb_schemaless?

      (attribute_names & self.class.attribute_names) - self.class.column_names
    end
  end
end
