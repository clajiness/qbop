require_relative 'events'
require 'sequel'

module Framework
  # A Rack body. Puma owns socket writes; no socket work happens in the publisher.
  class EventStream
    HEARTBEAT_SECONDS = 15
    SESSION_ENDED = "event: session-ended\ndata: \n\n".freeze

    def initialize(subscriber, events: Events, heartbeat: HEARTBEAT_SECONDS, session_check: nil)
      @subscriber = subscriber
      @events = events
      @heartbeat = heartbeat
      @session_check = session_check
    end

    def each
      return yield SESSION_ENDED unless authorized?

      # An empty data field is required for EventSource to dispatch a named event.
      yield "retry: 3000\nevent: refresh\ndata: \n\n"
      while (events = @subscriber.take(timeout: @heartbeat))
        return yield SESSION_ENDED unless authorized?

        yield frame(events)
      end
    rescue Sequel::DatabaseError
      # A temporary database error ends this stream and lets EventSource reconnect.
      nil
    ensure
      close
    end

    def close
      @events.unsubscribe(@subscriber)
    end

    private

    def frame(events)
      events.empty? ? ": heartbeat\n\n" : events.map { |event| "event: #{event}\ndata: \n\n" }.join
    end

    def authorized?
      !@session_check || @session_check.call
    end
  end
end
