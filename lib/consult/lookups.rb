# frozen_string_literal: true

require_relative 'consul_client'

module Consult
  # The Consul and Vault lookups that templates make.
  #
  # Templates look things up one at a time while ERB renders them, so a
  # template that loops over many servers waits on one round trip after
  # another. Two things cut that down:
  #
  # - Consul lookups reuse a kept-alive connection (one ConsulClient per
  #   thread) instead of opening a new one per lookup.
  # - Each template remembers the lookups its last successful render made.
  #   The next render of that template in the same process (for example after
  #   Consult.load, or when an app re-renders its database template) fetches
  #   all of them concurrently first, then renders from those results. A
  #   lookup the template didn't make last time, or whose prefetch failed, is
  #   fetched during the render as before.
  #
  # Concurrency comes from `lookup_concurrency` in consult.yml or the
  # CONSULT_LOOKUP_CONCURRENCY env var (default 8). Set it to 1 to turn
  # prefetching off.
  module Lookups
    KINDS = %i[key secret secrets service query].freeze
    DEFAULT_CONCURRENCY = 8
    MAX_REMEMBERED = 1_000

    @history = {}
    @mutex = Mutex.new
    @generation = 0

    class << self
      attr_reader :generation

      # Live lookup, the same calls the template functions have always made
      def fetch(kind, args)
        case kind
        when :key then consul.get(*args)
        when :secret then ::Vault.logical.read(*args)
        when :secrets then ::Vault.logical.list(*args)
        when :service then ::Diplomat::Service.get(*args)
        when :query then ::Diplomat::Query.execute(*args)
        else raise ArgumentError, "Unknown lookup: #{kind.inspect}"
        end
      end

      # Fetches the given [kind, args] calls concurrently. Returns a hash of
      # call => value for the calls that succeeded; failed calls are left out.
      def prefetch(calls)
        calls = calls.uniq
        workers = [concurrency, calls.size].min
        return {} if workers < 2

        queue = Queue.new
        calls.each { |call| queue << call }
        queue.close

        results = {}
        results_mutex = Mutex.new
        Array.new(workers) { Thread.new { prefetch_worker(queue, results, results_mutex) } }.each(&:join)
        results
      end

      def concurrency
        value = ENV['CONSULT_LOOKUP_CONCURRENCY'] || Consult.config.to_h[:lookup_concurrency]
        value.nil? || value.to_s.strip.empty? ? DEFAULT_CONCURRENCY : [value.to_i, 1].max
      end

      # The current thread's Consul client. Rebuilt after Consul is
      # reconfigured (Consult.load) and in a forked child, which must not
      # reuse its parent's sockets.
      def consul
        entry = Thread.current[:consult_consul_client]
        return entry[:client] if entry && entry[:pid] == Process.pid && entry[:generation] == generation

        entry[:client].close if entry && entry[:pid] == Process.pid
        client = ConsulClient.new
        Thread.current[:consult_consul_client] = {client: client, pid: Process.pid, generation: generation}
        client
      end

      def close_consul
        entry = Thread.current[:consult_consul_client]
        return unless entry

        entry[:client].close if entry[:pid] == Process.pid
        Thread.current[:consult_consul_client] = nil
      end

      # Called when Consul is (re)configured: clients built with other
      # settings are replaced on their next use. Given the settings, does
      # nothing when they haven't changed, so connections survive the
      # Consult.load that apps run before re-rendering a template.
      def reset!(settings = nil)
        @mutex.synchronize do
          return if settings && settings == @settings

          @settings = settings
          @generation += 1
        end
      end

      def history_for(name)
        @mutex.synchronize { @history.fetch(name, []).dup }
      end

      def remember(name, calls)
        calls = calls.uniq.first(MAX_REMEMBERED)
        @mutex.synchronize { @history[name] = calls }
      end

      def forget_all
        @mutex.synchronize { @history.clear }
      end

      private

      def prefetch_worker(queue, results, results_mutex)
        while (call = queue.pop)
          begin
            value = fetch(*call)
            results_mutex.synchronize { results[call] = value }
          rescue StandardError
            nil # left for the render to fetch (and raise) as usual
          end
        end
      ensure
        close_consul
      end
    end
  end
end
