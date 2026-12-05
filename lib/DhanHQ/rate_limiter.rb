# frozen_string_literal: true

require "concurrent"

module DhanHQ
  # Coarse-grained in-memory throttler matching the platform rate limits.
  class RateLimiter
    # Per-interval thresholds keyed by API type.
    #
    # Values are deliberately conservative client-side budgets: they follow this
    # repo's own documented operational limits (docs/DATA_API_PARAMETERS.md — market
    # feed 1/s, option chain 1 per 3s; skills/dhanhq-ruby/references/option-chain.md),
    # NOT the platform's published table, so the SDK stays well inside whatever
    # per-account enforcement the broker applies. Per-minute caps are not enforced
    # yet (all per_minute values are infinite except option chain); see the 4.1.0
    # review notes for the open question.
    # Global Stocks shares the order-API limits on its own tier so it can be
    # routed independently (it always stays on the production host).
    RATE_LIMITS = {
      order_api: { per_second: 10, per_minute: Float::INFINITY, per_hour: Float::INFINITY, per_day: 100_000 },
      global_stocks_api: { per_second: 10, per_minute: Float::INFINITY, per_hour: Float::INFINITY, per_day: 100_000 },
      data_api: { per_second: 5, per_minute: Float::INFINITY, per_hour: Float::INFINITY, per_day: 7_000 },
      quote_api: { per_second: 1, per_minute: Float::INFINITY, per_hour: Float::INFINITY, per_day: Float::INFINITY },
      option_chain: { per_second: 1.0 / 3, per_minute: 20, per_hour: 600, per_day: 4800 },
      non_trading_api: { per_second: 20, per_minute: Float::INFINITY, per_hour: Float::INFINITY,
                         per_day: Float::INFINITY }
    }.freeze

    # Seconds to wait between counter resets, per interval.
    RESET_INTERVALS = { per_minute: 60, per_hour: 3600, per_day: 86_400 }.freeze

    # Thread-safe shared rate limiters per API type
    @shared_limiters = Concurrent::Map.new
    @mutexes = Concurrent::Map.new

    class << self
      attr_reader :shared_limiters, :mutexes

      # Get or create a shared rate limiter instance for the given API type
      def for(api_type)
        @shared_limiters[api_type] ||= new(api_type)
      end
    end

    # Creates a rate limiter for a given API type.
    # Note: For proper rate limiting coordination, use RateLimiter.for(api_type) instead
    # of RateLimiter.new(api_type) to get a shared instance.
    #
    # @param api_type [Symbol] One of the keys from {RATE_LIMITS}.
    def initialize(api_type)
      @api_type = api_type
      @buckets = Concurrent::Hash.new
      @buckets[:last_request_time] = Time.at(0) if api_type == :option_chain
      # Track request timestamps for per-second limiting
      @request_times = []
      @window_start = Time.now
      initialize_buckets
      start_cleanup_threads
    end

    # Blocks until the current request is allowed by the configured limits.
    #
    # Deliberately never sleeps while holding `mutex` — the background
    # cleanup threads (see {#start_cleanup_threads}) need that same mutex to
    # reset the per-minute/hour/day counters. Holding it across a sleep loop
    # here would starve those threads out forever once a counter maxes out
    # (observed: a sustained high-volume run pins the data_api per-day bucket
    # at its cap and the process never recovers).
    #
    # @return [void]
    def throttle!
      mutex.synchronize do
        if @api_type == :option_chain
          last_request_time = @buckets[:last_request_time]

          sleep_time = 3 - (Time.now - last_request_time)
          if sleep_time.positive?
            DhanHQ.logger&.debug("[DhanHQ::RateLimiter] Sleeping #{sleep_time.round(2)}s (option_chain limit)")
            sleep(sleep_time)
          end

      wait_for_per_second_slot
      wait_for_bucket_capacity
      mutex.synchronize { record_request }
    end

    private

    def wait_for_option_chain_slot
      loop do
        sleep_time = mutex.synchronize { 3 - (Time.now - @buckets[:last_request_time]) }
        break if sleep_time <= 0

        puts "Sleeping for #{sleep_time.round(2)} seconds due to option_chain rate limit" if ENV["DHAN_DEBUG"] == "true"
        sleep(sleep_time)
      end
      mutex.synchronize { @buckets[:last_request_time] = Time.now }
    end

    def wait_for_per_second_slot
      per_second_limit = RATE_LIMITS[@api_type][:per_second]
      return unless per_second_limit && per_second_limit != Float::INFINITY

      loop do
        wait_time = mutex.synchronize do
          now = Time.now
          @request_times.reject! { |t| now - t >= 1.0 }
          break 0 if @request_times.size < per_second_limit

          1.0 - (now - @request_times.min)
        end
        break unless wait_time.positive?

        sleep(wait_time)
      end

      mutex.synchronize { @request_times << Time.now }
    end

    # NOTE: @request_times is only touched inside #throttle!, which holds the
    # per-tier mutex, so the plain Array needs no synchronization of its own.

    private

    # Gets or creates a mutex for this API type for thread-safe throttling
    def mutex
      self.class.mutexes[@api_type] ||= Mutex.new
    end

    # Prepares the counters used for each interval in {RATE_LIMITS}.
    def initialize_buckets
      RATE_LIMITS[@api_type].each_key do |interval|
        # Skip per_second as we handle it with timestamps
        next if interval == :per_second

        @buckets[interval] = Concurrent::AtomicFixnum.new(0)
      end
    end

    # Determines whether a request can be made without exceeding limits.
    #
    # @return [Boolean]
    def allow_request?
      RATE_LIMITS[@api_type].all? do |interval, limit|
        # Skip per_second check as it's handled in throttle! with timestamps
        next true if interval == :per_second

        @buckets[interval].value < limit
      end
    end

    # Increments the counters for each time window once a request is made.
    def record_request
      RATE_LIMITS[@api_type].each_key do |interval|
        # Skip per_second as it's handled with timestamps
        next if interval == :per_second

        @buckets[interval].increment
      end
    end

    # Spawns one reset thread per interval whose limit is finite. Intervals whose
    # limit is Float::INFINITY never block, so resetting them is a no-op and no
    # thread is created (quote and non-trading tiers end up with zero threads).
    # Threads die with the process; #shutdown exists for explicit teardown.
    def start_cleanup_threads
      @cleanup_threads = []
      @shutdown = Concurrent::AtomicBoolean.new(false)

      RESET_INTERVALS.each do |interval, seconds|
        limit = RATE_LIMITS[@api_type][interval]
        next if limit.nil? || limit >= Float::INFINITY

        @cleanup_threads << Thread.new do
          loop do
            break if @shutdown.true?

            sleep(seconds)
            break if @shutdown.true?

            mutex.synchronize do
              @buckets[interval]&.value = 0
            end
          end
        end
      end
    end

    # Shuts down cleanup threads gracefully
    def shutdown
      return if @shutdown.true?

      @shutdown.make_true
      @cleanup_threads&.each do |thread|
        thread&.wakeup if thread&.alive?
        thread&.join(5) # Wait up to 5 seconds for thread to finish
      end
    end
  end
end
