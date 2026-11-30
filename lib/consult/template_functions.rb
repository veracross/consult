# frozen_string_literal: true

module Consult
  module TemplateFunctions
    ############
    # Vault
    ############
    def secret(path)
      lookup(:secret, [path])
    end

    def secrets(path)
      lookup(:secrets, [path])
    end

    ############
    # Consul
    ############
    def service(key, scope: :all, options: {}, meta: {})
      lookup(:service, [key, scope, options, meta])
    end

    # Execute a prepared query
    def query(name_or_id, options: {})
      lookup(:query, [name_or_id, options])
    end

    # Return just the nodes from a prepared query
    def query_nodes(*args)
      query(*args)&.Nodes&.map { |node| node['Node'] }
    end

    def key(key, options: {}, not_found: :reject, found: :return)
      lookup(:key, [key, options, not_found, found])
    end

    # Every lookup goes through here. While a template renders, results
    # prefetched from its previous render are used when available (see
    # Consult::Lookups), and each call is recorded for the next render.
    def lookup(kind, args)
      call = [kind, args]
      @lookup_calls << call if @lookup_calls
      return @lookup_results[call] if @lookup_results && @lookup_results.key?(call)

      Lookups.fetch(kind, args)
    end

    ############
    # Utility
    ############
    # Provided as a bridge to consul-template/go conventions. Simply yields
    # back whatever was provided.
    def with(whatever)
      yield whatever
    end

    def timestamp
      Time.now.utc
    end

    # Indent a multi-line string by the provided amount.
    def indent(string, level, separator = "\n")
      string.split(separator).map do |line|
        ' ' * level + line
      end.join(separator)
    end
  end
end
