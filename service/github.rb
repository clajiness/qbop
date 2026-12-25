require_relative 'integration_http'

module Service
  # Handles interactions with the GitHub API for the Service module.
  class Github
    REQUEST_TIMEOUT = { open_timeout: 5, timeout: 10 }.freeze

    def initialize
      @conn = faraday_conn
    end

    def get_most_recent_tag
      response = @conn.get do |req|
        req.url 'repos/clajiness/qbop/tags'
        req.headers['Accept'] = 'application/vnd.github+json'
      end

      JSON.parse(response.body).first['name'] if response.success?
    rescue StandardError
      nil
    end

    private

    def faraday_conn
      IntegrationHttp.connection('https://api.github.com', setting: 'GitHub API address', timeout: REQUEST_TIMEOUT)
    end
  end
end
