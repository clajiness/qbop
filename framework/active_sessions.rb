require 'sequel'

module Framework
  # Checks Rodauth's active-session rows without writing on passive requests.
  class ActiveSessions
    TABLE = :account_active_session_keys
    NOW = Sequel.lit('CURRENT_TIMESTAMP').freeze
    CLEANUP_BATCH = 100

    attr_reader :idle_seconds, :lifetime_seconds

    def initialize(env = ENV)
      @idle_seconds = seconds(env, 'WEB_SESSION_IDLE_SECONDS', 1800)
      @lifetime_seconds = seconds(env, 'WEB_SESSION_MAX_AGE_SECONDS', 43_200)
      return if idle_seconds <= lifetime_seconds

      raise ArgumentError, 'WEB_SESSION_IDLE_SECONDS must not exceed WEB_SESSION_MAX_AGE_SECONDS'
    end

    def active?(scope, touch: false)
      live = scope.where(live_conditions)
      # One conditional UPDATE means neither expiry nor deletion can be undone by a touch.
      touch ? live.update(last_use: NOW) == 1 : !live.empty?
    end

    def prune(scope)
      expired = scope.exclude(live_conditions).select(:session_id).limit(CLEANUP_BATCH)
      scope.where(session_id: expired).delete
    end

    private

    def live_conditions
      Sequel.&(Sequel[:last_use] > cutoff(idle_seconds), Sequel[:created_at] > cutoff(lifetime_seconds))
    end

    def cutoff(seconds)
      Sequel.function(:datetime, NOW, "-#{seconds} seconds")
    end

    def seconds(env, name, default)
      value = Integer(env.fetch(name, default).to_s, 10, exception: false)
      return value if value&.between?(1, 2_147_483_647)

      raise ArgumentError, "#{name} must be an integer between 1 and 2147483647"
    end
  end
end
