defmodule Bloodier.TelemetryTest do
  # The events of every port go through one global module, so nothing else may run.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Bloodier.Sample, only: [compile: 3]

  setup do
    Process.register(self(), :telemetry_test)

    # What the library of this name has, as far as Bloodier uses it.
    Code.compile_string("""
    defmodule :telemetry do
      def execute(event, measures, metadata),
        do: send(:telemetry_test, {event, measures, metadata})
    end
    """)

    on_exit(fn ->
      :code.purge(:telemetry)
      :code.delete(:telemetry)
      :code.purge(:telemetry)
    end)
  end

  test "calls and lost processes are reported" do
    module =
      compile("Bloodier.TelemetryTest.Reports", "port: [timeout: 100]", """
      pub enum Bad { Zero }
      pub fn half(n: u64) -> u64 fails { Bad } {
          if n == 0 { fail Bad.Zero }
          n / 2
      }
      pub fn div(a: u64, b: u64) -> u64 { a / b }
      pub fn spin(n: u64) -> u64 { let x = n; while x != 0 { x = x.wrapping_mul(3) | 1 }; x }
      """)

    start_supervised!(module)

    assert module.half(4) == {:ok, 2}
    assert_received {[:bloodier, :port, :call], %{duration: duration}, metadata}
    assert duration > 0
    assert metadata == %{module: module, function: :half, arity: 1, result: :ok}

    assert_raise Bloodier.TrapError, fn -> module.div(1, 0) end
    assert_received {[:bloodier, :port, :call], _, %{function: :div, result: :raised}}
    assert_receive {[:bloodier, :port, :exit], %{queued: 0}, %{module: ^module, reason: :trap}}

    log =
      capture_log(fn ->
        assert_raise Bloodier.PortError, fn -> module.spin(1) end
        assert_receive {[:bloodier, :port, :exit], _, %{reason: :timeout}}
      end)

    assert_received {[:bloodier, :port, :call], _, %{function: :spin, result: :timeout}}
    assert log =~ inspect(module)
  end
end
