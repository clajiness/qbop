require 'sequel'
require_relative '../service/settings'

module Framework
  # Checks Rodauth's active-session rows without writing on passive requests.
  class ActiveSessions
    TABLE = :account_active_session_keys
    POLICY_SETTING = 'applied_browser_session_limits'.freeze
    NOW = Sequel.lit('CURRENT_TIMESTAMP').freeze
    CLEANUP_BATCH = 100

    attr_reader :idle_seconds, :lifetime_seconds

    def self.load(apply:)
      settings = Service::Settings.new
      return new(*settings.session_limits) unless apply

      Setting.db.transaction(mode: :immediate) do
        limits = settings.session_limits
        apply_policy(limits)
        new(*limits)
      end
    end

    def self.apply_policy(limits)
      policy = Setting.where(name: POLICY_SETTING)
      previous = policy.get(:value)
      current = limits.join(':')
      return if current == previous

      expire_previous_sessions(Setting.db[TABLE], previous)
      policy.insert_conflict(target: :name, update: { value: current }).insert(name: POLICY_SETTING, value: current)
    end
    private_class_method :apply_policy

    def self.expire_previous_sessions(rows, previous)
      # A row from before policy tracking has no reliable previous expiration limits.
      limits = previous.to_s.split(':', -1).map { |value| Integer(value, 10, exception: false) }
      return rows.delete unless limits.length == 2 &&
                                limits.all? { |limit| Service::Settings::SESSION_LIMIT_RANGE.cover?(limit) }

      new(*limits).remove_expired(rows)
    end
    private_class_method :expire_previous_sessions

    def initialize(idle_seconds, lifetime_seconds)
      @idle_seconds = idle_seconds
      @lifetime_seconds = lifetime_seconds
    end

    def active?(scope, touch: false)
      conditions = live_conditions
      live = conditions ? scope.where(conditions) : scope
      # One conditional UPDATE means neither expiry nor deletion can be undone by a touch.
      touch ? live.update(last_use: NOW) == 1 : !live.empty?
    end

    def prune(scope)
      conditions = live_conditions
      return 0 unless conditions

      expired = scope.exclude(conditions).select(:session_id).limit(CLEANUP_BATCH)
      scope.where(session_id: expired).delete
    end

    def remove_expired(scope)
      conditions = live_conditions
      scope.exclude(conditions).delete if conditions
    end

    private

    def live_conditions
      conditions = []
      conditions << (Sequel[:last_use] > cutoff(idle_seconds)) if idle_seconds.positive?
      conditions << (Sequel[:created_at] > cutoff(lifetime_seconds)) if lifetime_seconds.positive?
      Sequel.&(*conditions) unless conditions.empty?
    end

    def cutoff(seconds)
      Sequel.function(:datetime, NOW, "-#{seconds} seconds")
    end
  end
end
