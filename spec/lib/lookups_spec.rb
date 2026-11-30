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
  end
end
