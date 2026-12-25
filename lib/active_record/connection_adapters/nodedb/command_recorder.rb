module ActiveRecord
  module ConnectionAdapters
    module Nodedb
      # Lets a migration's `change` reverse the NodeDB helpers.
      #
      # Rails records a command only when CommandRecorder defines it, and
      # sends every other method to the live connection. A rollback then runs
      # the CREATE again.
      module CommandRecorder
        INVERSES = {
          create_collection: :drop_collection,
          create_timeseries: :drop_collection,
          create_kv: :drop_collection,
          create_columnar: :drop_collection,
          create_spatial: :drop_collection,
          create_document_strict: :drop_collection,
          create_fts: :drop_collection,
          create_vector_index: :drop_vector_index,
          create_fulltext_index: :drop_fulltext_index,
          create_array: :drop_array
        }.freeze

        # A drop does not carry the definition that a new create needs.
        # `execute_nodedb` runs any SQL, so it is irreversible as `execute` is.
        IRREVERSIBLE = (INVERSES.values.uniq + [:execute_nodedb]).freeze

        # Each one inverts to the other and keeps every argument, `on:` included.
        ROW_POLICY = %i[create_rls_policy drop_rls_policy].freeze

        # Extends the recorder of a NodeDB connection only, so the recorder of
        # another adapter in the same app stays as Rails made it.
        module Hook
          def initialize(delegate = nil)
            super
            extend(Nodedb::CommandRecorder) if delegate.is_a?(NodedbAdapter)
          end
        end

        (INVERSES.keys + IRREVERSIBLE + ROW_POLICY).each do |command|
          define_method(command) { |*args, &block| record(command, args, &block) }
          ruby2_keywords(command)
        end

        private

        def invert_create_rls_policy(args, &_block) = [:drop_rls_policy, args]

        # NodeDB does not report the predicate, so `using:` must come from the
        # migration. An omitted `for:` or `restrictive:` takes its default.
        def invert_drop_rls_policy(args, &_block)
          name, options = args
          unless options.is_a?(Hash) && options[:using].present?
            raise ActiveRecord::IrreversibleMigration,
              "drop_rls_policy is not reversible without using:. Pass using:, or define `up` and `down` in place of `change`."
          end

          [:create_rls_policy, [name, Hash.ruby2_keywords_hash(options.except(:if_exists))]]
        end

        INVERSES.each do |command, inverse|
          define_method(:"invert_#{command}") { |args, &_block| [inverse, [args.first]] }
        end

        IRREVERSIBLE.each do |command|
          define_method(:"invert_#{command}") do |_args, &_block|
            raise ActiveRecord::IrreversibleMigration,
              "#{command} is not reversible. Define `up` and `down` in place of `change`."
          end
        end
      end
    end
  end
end

ActiveRecord::Migration::CommandRecorder.prepend(ActiveRecord::ConnectionAdapters::Nodedb::CommandRecorder::Hook)
