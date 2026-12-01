# frozen_string_literal: true

module Consult
  # Reads Consul keys over a connection that stays open between lookups.
  #
  # Diplomat's class-level calls (Diplomat::Kv.get) build a new client, and a
  # new Faraday connection, for every lookup, so every lookup pays for a new
  # TCP and TLS handshake. Against a distant Consul the handshake costs more
  # than the lookup itself. This builds one Faraday connection per client and
  # reuses it, with the net-http-persistent adapter when it's available (the
  # vault gem already depends on net-http-persistent, and Faraday 1.x bundles
  # the adapter; Faraday 2 needs the faraday-net_http_persistent gem).
  #
  # Don't share a client between threads: Diplomat keeps per-request state on
  # the client instance. Consult::Lookups.consul hands out one per thread.
  class ConsulClient
    class << self
      # The Diplomat settings that a client's connection is built from
      def settings(configuration = ::Diplomat.configuration)
        [configuration.url, configuration.options, configuration.middleware]
      end

      def persistent_adapter?
        return @persistent_adapter if defined?(@persistent_adapter)

        @persistent_adapter = load_persistent_adapter
      end

      private

      def load_persistent_adapter
        # Faraday 0.x's adapter predates net-http-persistent 3+, which vault requires
        return false if Gem::Version.new(Faraday::VERSION) < Gem::Version.new('1.0')

        begin
          require 'faraday/net_http_persistent'
        rescue LoadError
          nil # Faraday 1.x registers the adapter itself; Faraday 2 needs the gem
        end
        require 'net/http/persistent'
        Faraday::Adapter.lookup_middleware(:net_http_persistent)
        true
      rescue StandardError, LoadError
        false
      end
    end

    attr_reader :connection

    def initialize(configuration = ::Diplomat.configuration)
      @connection = build_connection(configuration)
      @kv = ::Diplomat::Kv.new(@connection)
    end

    # Same arguments and behavior as Diplomat::Kv.get
    def get(key, options = {}, not_found = :reject, found = :return)
      @kv.get(key, options, not_found, found)
    end

    def close
      @connection.close if @connection.respond_to?(:close)
    rescue StandardError
      nil
    end

    private

    # Mirrors Diplomat::RestClient#build_connection for reads. Diplomat::Kv#get
    # reads through Diplomat's non-raising connection and checks the response
    # status itself, so this leaves out the raise_error middleware too.
    def build_connection(configuration)
      Faraday.new(configuration.url, configuration.options) do |faraday|
        configuration.middleware.each do |middleware|
          faraday.use middleware
        end

        faraday.request :url_encoded
        # Consul expects repeated query params rather than `key[]` lists
        faraday.options[:params_encoder] = Faraday::FlatParamsEncoder

        if self.class.persistent_adapter?
          faraday.adapter :net_http_persistent
        else
          faraday.adapter Faraday.default_adapter
        end
      end
    end
  end
end
