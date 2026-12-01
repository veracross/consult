# frozen_string_literal: true

require 'tmpdir'

RSpec.describe Consult::Lookups do
  before do
    Consult.load config_dir: 'spec/support'
    described_class.forget_all
  end

  after do
    described_class.forget_all
    ENV.delete('CONSULT_LOOKUP_CONCURRENCY')
  end

  describe '.prefetch' do
    let(:calls) { (1..10).map { |i| [:key, ["servers/#{i}/dns", {}, :reject, :return]] } }

    it 'fetches the calls concurrently' do
      ENV['CONSULT_LOOKUP_CONCURRENCY'] = '10'
      allow(described_class).to receive(:fetch) do |_kind, args|
        sleep 0.2
        "value of #{args.first}"
      end

      started = Time.now
      results = described_class.prefetch(calls)

      expect(Time.now - started).to be < 1.0 # one at a time would take 2 seconds
      expect(results.size).to eq(10)
      expect(results[calls.first]).to eq('value of servers/1/dns')
    end

    it 'leaves out calls that fail, for the render to fetch again' do
      allow(described_class).to receive(:fetch) do |_kind, args|
        raise IOError, 'connection reset' if args.first == 'secret/bad'

        'secret value'
      end

      expect(described_class.prefetch([[:secret, ['secret/ok']], [:secret, ['secret/bad']]]))
        .to eq([:secret, ['secret/ok']] => 'secret value')
    end

    it 'keeps nil results, so they are not fetched again' do
      allow(described_class).to receive(:fetch).and_return(nil)

      results = described_class.prefetch([[:secret, ['secret/a']], [:secret, ['secret/b']]])
      expect(results).to eq([:secret, ['secret/a']] => nil, [:secret, ['secret/b']] => nil)
    end

    it 'is turned off by a concurrency of 1' do
      ENV['CONSULT_LOOKUP_CONCURRENCY'] = '1'
      expect(described_class).not_to receive(:fetch)

      expect(described_class.prefetch(calls)).to eq({})
    end
  end

  describe '.repeatable?' do
    it 'is false only for Vault reads that come with a lease' do
      expect(described_class.repeatable?(:secret, Vault::Secret.new(lease_id: 'database/creds/app/x1'))).to be(false)
      expect(described_class.repeatable?(:secret, Vault::Secret.new(lease_id: ''))).to be(true)
      expect(described_class.repeatable?(:secret, nil)).to be(true)
      expect(described_class.repeatable?(:secrets, Vault::Secret.new(lease_id: ''))).to be(true)
      expect(described_class.repeatable?(:key, 'value')).to be(true)
    end
  end

  describe '.concurrency' do
    it 'defaults to 8' do
      expect(described_class.concurrency).to eq(8)
    end

    it 'can be set with CONSULT_LOOKUP_CONCURRENCY' do
      ENV['CONSULT_LOOKUP_CONCURRENCY'] = '3'
      expect(described_class.concurrency).to eq(3)
    end

    it 'can be set with lookup_concurrency in consult.yml' do
      allow(Consult).to receive(:config).and_return(lookup_concurrency: 4)
      expect(described_class.concurrency).to eq(4)
    end
  end

  describe '.consul' do
    it 'reuses one client per thread until Consul is reconfigured' do
      client = described_class.consul
      expect(described_class.consul).to be(client)

      described_class.reset!
      expect(described_class.consul).not_to be(client)
    end

    it 'keeps the client when Consul is reconfigured with the same settings' do
      client = described_class.consul
      Consult.load config_dir: 'spec/support'

      expect(described_class.consul).to be(client)
    end

    it 'rebuilds the client when connection options were changed in place' do
      Diplomat.configuration.options[:ssl] = {verify: true}
      Consult.configure_consul
      client = described_class.consul

      Diplomat.configuration.options[:ssl][:verify] = false
      Consult.configure_consul
      expect(described_class.consul).not_to be(client)
    ensure
      Diplomat.configuration.options.delete(:ssl)
    end

    it 'rebuilds the client when the middleware changes' do
      middleware = Diplomat.configuration.middleware
      client = described_class.consul

      Diplomat.configuration.middleware = middleware + [Class.new(Faraday::Middleware)]
      Consult.configure_consul
      expect(described_class.consul).not_to be(client)
    ensure
      Diplomat.configuration.middleware = middleware
    end

    it 'gives each thread its own client' do
      client = described_class.consul
      expect(Thread.new { described_class.consul }.value).not_to be(client)
    end

    it "builds a new client in a forked child, without closing the parent's connection" do
      parent_client = described_class.consul
      allow(Process).to receive(:pid).and_return(Process.pid + 1)

      expect(parent_client).not_to receive(:close)
      expect(described_class.consul).not_to be(parent_client)
    end
  end

  describe 'rendering' do
    let(:dir) { Dir.mktmpdir }
    let(:config) { {path: File.join(dir, 'servers.erb'), dest: File.join(dir, 'servers.txt')} }

    before do
      File.write(config[:path], <<~'ERB')
        <% %w[a b c].each do |server| -%>
        <%= server %>: <%= key("servers/#{server}/dns") %> <%= secret("secret/#{server}") %>
        <% end -%>
      ERB
    end

    after { FileUtils.remove_entry(dir) }

    it "prefetches the previous render's lookups and renders from them" do
      allow(described_class).to receive(:fetch) { |kind, args| "#{kind}(#{args.first})" }
      first = Consult::Template.new(:servers, config).render(save: false)

      expect(first).to include('a: key(servers/a/dns) secret(secret/a)')
      expect(described_class).to have_received(:fetch).exactly(6).times
      expect(described_class.history_for(:servers).size).to eq(6)

      fetched_on = []
      allow(described_class).to receive(:fetch) do |kind, args|
        fetched_on << Thread.current
        "#{kind}(#{args.first})"
      end
      second = Consult::Template.new(:servers, config).render(save: false)

      expect(second).to eq(first)
      expect(fetched_on.size).to eq(6)
      expect(fetched_on).not_to include(Thread.current) # all six came from prefetch threads
    end

    it 'fetches during the render whatever the prefetch could not' do
      allow(described_class).to receive(:fetch) { |kind, args| "#{kind}(#{args.first})" }
      Consult::Template.new(:servers, config).render(save: false)

      allow(described_class).to receive(:fetch) do |kind, args|
        raise IOError, 'connection reset' if Thread.current != Thread.main && args.first == 'secret/b'

        "#{kind}(#{args.first})"
      end
      result = Consult::Template.new(:servers, config).render(save: false)

      expect(result).to include('b: key(servers/b/dns) secret(secret/b)')
    end

    it 'renders one template on several threads at once' do
      template = Consult::Template.new(:servers, config)
      allow(described_class).to receive(:fetch) do |kind, args|
        sleep(Thread.current[:slow] ? 0.1 : 0.01)
        "#{kind}(#{args.first})"
      end

      slow = Thread.new do
        Thread.current[:slow] = true
        template.render(save: false)
      end
      sleep 0.05 # the fast render starts and finishes while the slow one is part way through
      fast = template.render(save: false)

      expect(fast).to include('a: key(servers/a/dns) secret(secret/a)')
      expect(slow.value).to eq(fast)
      expect(described_class.history_for(:servers).size).to eq(6)
    end

    it 'uses each prefetched result once, so repeated lookups get their own values' do
      File.write(config[:path], <<~'ERB')
        <% first = key('servers/a/dns'); first << ' (changed)' -%>
        <%= first %>, <%= key('servers/a/dns') %>, <%= key('servers/b/dns') %>
      ERB
      fetched_on = []
      allow(described_class).to receive(:fetch) do |kind, args|
        fetched_on << [Thread.current, args.first]
        String.new("#{kind}(#{args.first})")
      end

      Consult::Template.new(:servers, config).render(save: false)
      fetched_on.clear
      result = Consult::Template.new(:servers, config).render(save: false)

      expect(result).to eq("key(servers/a/dns) (changed), key(servers/a/dns), key(servers/b/dns)\n")
      expect(fetched_on).to include([Thread.current, 'servers/a/dns']) # the second lookup of servers/a/dns
      expect(fetched_on.size).to eq(3)
    end

    it 'does not prefetch Vault reads that come with a lease' do
      File.write(config[:path], <<~'ERB')
        <% app = secret('secret/app'); creds = secret('database/creds/app') -%>
        <%= app.data[:password] %> <%= creds.data[:password] %> <%= key('servers/a/dns') %>
      ERB
      reads = Hash.new(0)
      allow(described_class).to receive(:fetch) do |kind, args|
        next "key(#{args.first})" unless kind == :secret

        path = args.first
        reads[path] += 1
        lease_id = path.start_with?('database/creds/') ? "#{path}/lease#{reads[path]}" : ''
        Vault::Secret.new(lease_id: lease_id, data: {password: "#{path} #{reads[path]}"})
      end

      Consult::Template.new(:servers, config).render(save: false)
      expect(described_class.history_for(:servers).map { |_kind, args| args.first })
        .to contain_exactly('secret/app', 'servers/a/dns')

      result = Consult::Template.new(:servers, config).render(save: false)
      expect(result).to eq("secret/app 2 database/creds/app 2 key(servers/a/dns)\n")
      expect(reads).to eq('secret/app' => 2, 'database/creds/app' => 2) # one read each per render
    end

    it 'makes service lookups live every time, filling in meta' do
      File.write(config[:path], <<~'ERB')
        <% meta = {}; nodes = service('web', meta: meta) -%>
        <%= nodes.size %> <%= meta[:index] %> <%= key('servers/a/dns') %> <%= key('servers/b/dns') %>
      ERB
      allow(described_class).to receive(:fetch) { |kind, args| "#{kind}(#{args.first})" }
      allow(Diplomat::Service).to receive(:get) do |_key, _scope, _options, meta|
        meta[:index] = '42'
        [:node]
      end

      2.times do
        expect(Consult::Template.new(:servers, config).render(save: false))
          .to eq("1 42 key(servers/a/dns) key(servers/b/dns)\n")
      end
      expect(Diplomat::Service).to have_received(:get).twice
      expect(described_class.history_for(:servers).map(&:first)).to eq(%i[key key])
    end
  end
end
