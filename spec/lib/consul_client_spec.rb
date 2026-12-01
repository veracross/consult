# frozen_string_literal: true

RSpec.describe Consult::ConsulClient do
  before { Consult.load config_dir: 'spec/support' }

  it 'keeps its connection open with net-http-persistent when available' do
    skip 'net-http-persistent adapter is not available' unless described_class.persistent_adapter?

    adapter = described_class.new.connection.builder.adapter
    expect(adapter.klass.name).to include('NetHttpPersistent')
  end

  it 'reads keys like Diplomat::Kv.get' do
    client = described_class.new

    expect(client.get('infrastructure/db1/dns')).to eq('db1.local.net')
    expect(client.get('infrastructure/missing/dns', {}, :return)).to eq('')
    expect { client.get('infrastructure/missing/dns') }.to raise_error(Diplomat::KeyNotFound)
  end
end
