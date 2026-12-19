defmodule Pea.RetryTest do
  use ExUnit.Case, async: true

  doctest Pea.Retry

  alias Pea.{Error, Retry}

  describe "new/1" do
    test "defaults" do
      policy = Retry.new([])

      assert %Retry{max_retries: 12, base_ms: 1_000, max_ms: 60_000, jitter: 0.25} = policy
      assert policy.retryable? == (&Retry.retryable?/1)
    end

    test "takes each option" do
      always = fn _error -> true end

      policy =
        Retry.new(max_retries: 3, base_ms: 10, max_ms: 20, jitter: 0, retryable?: always)

      assert %Retry{max_retries: 3, base_ms: 10, max_ms: 20, jitter: 0} = policy
      assert policy.retryable? == always
    end

    test "returns a policy unchanged" do
      policy = Retry.new(max_retries: 3, jitter: 0)

      assert Retry.new(policy) == policy
    end

    test "refuses anything but a policy or a keyword list" do
      for other <- [nil, %{max_retries: 3}, :fast] do
        assert_raise ArgumentError, ~r/a retry policy is a Pea.Retry struct/, fn ->
          Retry.new(other)
        end
      end
    end

    test "refuses a key it does not know, naming it" do
      assert_raise ArgumentError, ~r/:bogus is not a retry option/, fn ->
        Retry.new(bogus: 1)
      end
    end

    test "refuses a value of the wrong shape, naming the key" do
      for {key, value} <- [
            max_retries: -1,
            max_retries: 1.5,
            base_ms: 0,
            max_ms: 0,
            jitter: 1.5,
            jitter: -0.1,
            retryable?: fn -> true end
          ] do
        assert_raise ArgumentError, ~r/is not a value for #{inspect(key)}/, fn ->
          Retry.new([{key, value}])
        end
      end
    end
  end

  describe "retryable?/1" do
    test "transport, timeout and crash failures" do
      for type <- [:transport, :timeout, :crash] do
        assert Retry.retryable?(Error.new(type))
      end
    end

    test "protocol, aborted and missing credentials are not" do
      for type <- [:protocol, :aborted, :missing_credentials] do
        refute Retry.retryable?(Error.new(type))
      end
    end

    test "rate limits, overloads and server faults" do
      for type <- [:rate_limited, :overloaded, :server_error] do
        assert Retry.retryable?(Error.new(type))
      end
    end

    test "a plain HTTP or stream error is not, whatever the status" do
      for status <- [400, 401, 403, 404, 413, 503] do
        refute Retry.retryable?(Error.new(:http, status: status))
      end

      refute Retry.retryable?(Error.new(:stream_exception, provider_code: "brand_new"))
    end

    test "a context overflow is never retried, whatever the status" do
      refute Retry.retryable?(Error.new(:context_overflow, status: 429))
    end
  end

  describe "delay_ms/3" do
    @error Error.new(:http, status: 529)

    test "doubles from the base and stops at the cap" do
      policy = Retry.new(base_ms: 100, max_ms: 1_000)

      assert Enum.map(1..6, &Retry.delay_ms(policy, &1, @error)) ==
               [100, 200, 400, 800, 1_000, 1_000]
    end

    test "retry-after replaces the computed wait" do
      policy = Retry.new(base_ms: 100, max_ms: 10_000)
      error = Error.new(:http, status: 429, detail: %{retry_after_ms: 7_000})

      assert Retry.delay_ms(policy, 1, error) == 7_000
      assert Retry.delay_ms(policy, 5, error) == 7_000
    end

    test "retry-after is capped" do
      policy = Retry.new(base_ms: 100, max_ms: 1_000)
      error = Error.new(:http, status: 429, detail: %{retry_after_ms: 7_000})

      assert Retry.delay_ms(policy, 1, error) == 1_000
    end

    test "a detail without retry-after is ignored" do
      policy = Retry.new(base_ms: 100, max_ms: 1_000)

      assert Retry.delay_ms(policy, 1, Error.new(:http, status: 500, detail: nil)) == 100

      assert Retry.delay_ms(policy, 1, Error.new(:http, status: 500, detail: %{body_bytes: 3})) ==
               100

      assert Retry.delay_ms(policy, 1, Error.new(:http, status: 500, detail: :other)) == 100
    end
  end

  describe "jitter_span/2" do
    test "is the fraction of the wait" do
      assert Retry.jitter_span(Retry.new(jitter: 0.5), 1_000) == 500
      assert Retry.jitter_span(Retry.new(jitter: 0), 1_000) == 0
      assert Retry.jitter_span(Retry.new(jitter: 1), 7) == 7
    end
  end

  describe "next/3" do
    @overloaded Error.new(:overloaded, status: 529)

    test "retries up to max_retries, waiting delay_ms/3" do
      policy = Retry.new(max_retries: 3, base_ms: 10, max_ms: 20, jitter: 0)

      assert Enum.map(1..4, &Retry.next(policy, &1, @overloaded)) ==
               [{:retry, 10}, {:retry, 20}, {:retry, 20}, :give_up]
    end

    test "gives up at once with max_retries: 0" do
      assert Retry.next(Retry.new(max_retries: 0), 1, @overloaded) == :give_up
    end

    test "asks the policy's retryable?" do
      never = Retry.new(retryable?: fn _error -> false end)
      always = Retry.new(retryable?: fn _error -> true end, jitter: 0)

      assert Retry.next(never, 1, @overloaded) == :give_up
      assert Retry.next(always, 1, Error.new(:http, status: 401)) == {:retry, 1_000}
    end

    test "never retries a context overflow" do
      always = Retry.new(retryable?: fn _error -> true end)

      assert Retry.next(always, 1, Error.new(:context_overflow, status: 400)) == :give_up
    end

    test "adds a jitter of up to jitter_span/2" do
      policy = Retry.new(base_ms: 1_000, jitter: 1)

      waits = for _ <- 1..200, do: elem(Retry.next(policy, 1, @overloaded), 1)

      assert Enum.all?(waits, &(&1 in 1_000..2_000))
      assert length(Enum.uniq(waits)) > 1
    end

    test "jitter goes on top of a retry-after" do
      policy = Retry.new(jitter: 0.5)
      error = Error.new(:rate_limited, detail: %{retry_after_ms: 2_000})

      waits = for _ <- 1..50, do: elem(Retry.next(policy, 1, error), 1)

      assert Enum.all?(waits, &(&1 in 2_000..3_000))
    end
  end
end
