defmodule Bloodier.Telemetry do
  @moduledoc """
  What Bloodier reports, for logs and metrics.

  If the `:telemetry` library is there, as it is in every Phoenix application, these events
  are sent:

    * `[:bloodier, :port, :call]` - after each call of a module with `port:`. Measures
      `duration`, in native time units, with the wait for a free process. Metadata: `module`,
      `function`, `arity` and `result`, which is `:ok`, `:raised` or the `reason` of a
      `Bloodier.PortError`.
    * `[:bloodier, :port, :exit]` - when a process was lost, and is replaced. Measures `queued`,
      the calls waiting at that moment. Metadata: `module` and `reason`, as in
      `Bloodier.PortError`, or `:trap`.

  Every process that is lost for a reason other than a trap is also logged as a warning.
  `Bloodier.Port.status/1` tells how busy a module is, for a poller. NIFs send nothing, since
  that would cost more than most of them do.
  """

  @doc false
  # Runs one call, and reports how it went.
  def span(event, module, function, args, run) do
    if enabled?() do
      start = System.monotonic_time()

      finish = fn result ->
        metadata = %{module: module, function: function, arity: length(args), result: result}
        execute(event, %{duration: System.monotonic_time() - start}, metadata)
      end

      try do
        run.()
      rescue
        e in Bloodier.PortError ->
          finish.(e.reason)
          reraise e, __STACKTRACE__

        e ->
          finish.(:raised)
          reraise e, __STACKTRACE__
      else
        value ->
          finish.(:ok)
          value
      end
    else
      run.()
    end
  end

  @doc false
  def enabled?, do: function_exported?(:telemetry, :execute, 3)

  @doc false
  def execute(event, measurements, metadata) do
    # Not a dependency, so the compiler must not look for it.
    if enabled?(), do: apply(:telemetry, :execute, [event, measurements, metadata])
    :ok
  end
end
