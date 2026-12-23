require_relative '../support/database_helper'
require_relative '../support/settings_secret_helper'
require_relative '../../service/helpers'

RSpec.describe 'Integration credential destination settings' do # rubocop:disable Metrics/BlockLength
  include_context 'encrypted settings'

  before { SpecDatabase.reset! }

  it 'validates the shape of stored bindings and accepts the legacy digest format' do
    destinations = Service::IntegrationDestinations
    digest = 'a' * 64
    binding = { 'destination' => digest, 'legacy_address' => 'b' * 64, 'revision' => 'c' * 32 }
    expect(destinations.record(digest)).to eq('destination' => digest)
    expect(destinations.record(JSON.generate(binding))).to eq(binding)
    expect(destinations.record(JSON.generate(binding.slice('revision')))).to eq(binding.slice('revision'))

    ['[]', 'null', '"secret-shaped-input"', '{"destination":{}}', '{"revision":false}',
     JSON.generate(binding.slice('legacy_address')), '{"private-field":true}'].each do |invalid|
      diagnostic = 'Integration destination record is unreadable'
      expect { destinations.record(invalid) }
        .to raise_error(Service::IntegrationError::ConfigurationError, diagnostic) do |error|
          expect(error.cause).to be_nil
        end
    end
  end

  it 'keeps saved credentials bound across settings instances and allows a deliberate move after they are cleared' do
    settings.set(:qbit_addr, 'https://qbit.test/proxy')
    settings.set(:qbit_api_key, 'initial-synthetic-token')
    settings.set(:qbit_pass, 'synthetic-fallback-password')
    other_settings = Service::Settings.new(encryption_key_path: key_path)

    other_settings.set(:qbit_addr, 'https://QBIT.test:443/proxy/')
    expect { other_settings.set(:qbit_addr, 'https://qbit.test/other') }
      .to raise_error(Service::Settings::ValidationError, /QBIT_ADDR needs destination confirmation/)
    expect { other_settings.set(:qbit_addr, 'http://qbit.test/proxy') }
      .to raise_error(Service::Settings::ValidationError, /QBIT_ADDR needs destination confirmation/)
    expect(Setting[name: 'qbit_addr'].value).to eq('https://QBIT.test:443/proxy/')

    other_settings.delete(:qbit_api_key)
    expect { other_settings.set(:qbit_addr, 'https://other.test') }
      .to raise_error(Service::Settings::ValidationError, /QBIT_ADDR needs destination confirmation/)
    other_settings.delete(:qbit_pass)
    other_settings.set(:qbit_addr, 'https://other.test')
    other_settings.set(:qbit_api_key, 'replacement-synthetic-token')
    expect(other_settings.value(:qbit_addr)).to eq('https://other.test')
  end

  it 'rejects deleting a saved Gluetun URL when its credentials would move to the default URL' do
    settings.set(:gluetun_addr, 'http://custom-gluetun:8000/control')
    settings.set(:gluetun_api_key, 'synthetic-gluetun-key')

    expect do
      settings.delete(:gluetun_addr)
    end.to raise_error(Service::Settings::ValidationError,
                       /GLUETUN_ADDR needs destination confirmation/)
    expect(settings.value(:gluetun_addr)).to eq('http://custom-gluetun:8000/control')
  end

  it 'fails closed for WireGuard tools when an ENV override changes the destination of saved credentials' do
    settings.set(:opnsense_interface_addr, 'https://firewall.test/private-prefix')
    settings.set(:opnsense_api_key, 'synthetic-firewall-key')
    settings.set(:opnsense_api_secret, 'synthetic-firewall-secret')
    ENV['OPN_INTERFACE_ADDR'] = 'https://other.test/submitted-prefix'

    operation = -> { Service::Helpers.new.wireguard_config }
    expect(&operation).to raise_error(Service::IntegrationError,
                                      /OPN_INTERFACE_ADDR needs destination confirmation/) do |error|
      expect(error.full_message).not_to include('firewall.test', 'other.test', 'private-prefix', 'submitted-prefix',
                                                'synthetic-firewall-key', 'synthetic-firewall-secret')
      expect(error.cause).to be_nil
    end
    expect(Service::Settings.new.value(:opnsense_interface_addr)).to eq(ENV['OPN_INTERFACE_ADDR'])
  end

  it 'requires confirmation for ENV-only credentials when there is no prior destination record' do
    ENV.update('OPN_INTERFACE_ADDR' => 'https://firewall.test', 'OPN_API_KEY' => 'synthetic-env-key',
               'OPN_API_SECRET' => 'synthetic-env-secret')

    expect { Service::Helpers.new.wireguard_config }
      .to raise_error(Service::IntegrationError, /needs destination confirmation/)
    expect(Setting.count).to eq(0)
  end
end
