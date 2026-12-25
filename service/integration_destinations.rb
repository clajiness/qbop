require 'digest'
require 'openssl'
require 'securerandom'
require_relative 'integration_url'

module Service
  # Destination records and opaque revisions shared by settings writes and client snapshots.
  module IntegrationDestinations
    class StaleRevision < IntegrationError; end
    class ConfirmationRequired < IntegrationError::ConfigurationError; end
    class Disabled < IntegrationError; end

    CREDENTIALS = {
      gluetun_addr: %i[gluetun_api_key gluetun_user gluetun_pass].freeze,
      opnsense_interface_addr: %i[opnsense_api_key opnsense_api_secret].freeze,
      qbit_addr: %i[qbit_api_key qbit_user qbit_pass].freeze
    }.freeze
    OPTIONS = {
      gluetun_addr: %i[gluetun_ssl_verify],
      opnsense_interface_addr: %i[opnsense_ssl_verify opnsense_alias_name opnsense_skip],
      qbit_addr: %i[qbit_ssl_verify qbit_skip]
    }.transform_values(&:freeze).freeze
    TLS_KEYS = { gluetun_addr: :gluetun_ssl_verify, opnsense_interface_addr: :opnsense_ssl_verify,
                 qbit_addr: :qbit_ssl_verify }.freeze
    LABELS = {
      gluetun_addr: 'GLUETUN_ADDR', opnsense_interface_addr: 'OPN_INTERFACE_ADDR', qbit_addr: 'QBIT_ADDR'
    }.freeze
    REVISION_KEY = SecureRandom.random_bytes(32).freeze
    DESTINATION_DIGEST = /\A[0-9a-f]{64}\z/
    RECORD_FIELDS = { 'destination' => DESTINATION_DIGEST, 'legacy_address' => DESTINATION_DIGEST,
                      'revision' => /\A[0-9a-f]{32}\z/ }.freeze
    private_constant :REVISION_KEY, :DESTINATION_DIGEST, :RECORD_FIELDS

    def self.address_key(key)
      CREDENTIALS.keys.find { |address| keys(address).include?(key) }
    end

    def self.keys(address)
      [address, *CREDENTIALS.fetch(address), *OPTIONS.fetch(address)]
    end

    def self.binding_key(address) = "integration_destination_#{address}"
    def self.previous_key(address) = "integration_previous_#{address}"

    def self.record(value)
      return {} unless value

      # Earlier changeset builds used an unversioned destination digest.
      return { 'destination' => value } if DESTINATION_DIGEST.match?(value)

      record = JSON.parse(value)
      return record if valid_record?(record)

      raise IntegrationError::ConfigurationError.safe('Integration destination record is unreadable')
    rescue JSON::ParserError, TypeError
      raise IntegrationError::ConfigurationError.safe('Integration destination record is unreadable'), cause: nil
    end

    def self.valid_record?(record)
      record.is_a?(Hash) && (!record.key?('legacy_address') || record.key?('destination')) &&
        record.all? { |field, value| RECORD_FIELDS[field]&.match?(value) }
    end
    private_class_method :valid_record?

    def self.revision(address, values)
      OpenSSL::HMAC.hexdigest('SHA256', REVISION_KEY, Marshal.dump([address, values]))
    end

    def self.check_revision!(actual, expected)
      return if actual == expected

      raise StaleRevision.safe('Integration settings changed. Reload the page and try again.')
    end

    def self.parse(address, value)
      IntegrationUrl.parse(value, setting: LABELS.fetch(address), allow_userinfo: address == :gluetun_addr)
    end

    def self.identity(address, value, strict: false)
      Digest::SHA256.hexdigest(IntegrationUrl.destination(parse(address, value)))
    rescue IntegrationUrl::InvalidBaseUrl
      raise if strict

      nil
    end

    def self.legacy_url(address, value)
      uri = parse(address, value)
      uri.path = '' unless address == :gluetun_addr
      uri.user = nil
      uri.to_s
    end

    def self.effective_url(address, value, binding)
      return legacy_url(address, value) if binding['legacy_address'] &&
                                           identity(address, value) == binding['legacy_address']

      value
    end

    def self.confirmation_required!(address)
      raise ConfirmationRequired.safe("#{LABELS.fetch(address)} needs destination confirmation in Settings.")
    end
  end
end
