defmodule Bloodier.PortError do
  @moduledoc """
  Raised when code in a separate process gives no answer.

  `reason` is one of:

    * `:timeout` - the call took longer than `timeout:` and was stopped
    * `:memory` - the process used more than `max_memory:`
    * `{:exit, status}` - the process ended, by itself or in a crash
    * `:queue_timeout` - no process was free within `queue_timeout:`
    * `:overloaded` - `max_queue:` calls were waiting already
    * `:not_started` - the module is not in a supervision tree
    * `:stopped` - the module was stopped during the call, as when the application ends
    * `{:start, why}` - the process could not start
    * `:too_large` - the arguments are over 4 GB
    * `{:reply_too_large, limit}` - the answer is over `max_reply:` bytes
    * `:nested` - a function that Blood called made a call that needs one more process

  The VM and other processes are not affected, and the next call gets a new process.
  """
  defexception [:module, :function, :arity, :reason]

  @impl true
  def message(e) do
    call = "#{inspect(e.module)}#{e.function && ".#{e.function}/#{e.arity}"}"
    {what, fix} = explain(e.reason, e)
    "#{call} #{what}" <> if(fix, do: "\n  fix: #{fix}", else: "")
  end

  defp explain(:timeout, _),
    do: {"took too long and was stopped", "raise `timeout:`, or give the call less work"}

  defp explain(:memory, _),
    do:
      {"used too much memory and was stopped", "raise `max_memory:`, or give the call less work"}

  defp explain(:queue_timeout, _),
    do:
      {"waited too long for a free process",
       "raise `size:` to run more calls at once, or `queue_timeout:`"}

  defp explain(:overloaded, _),
    do:
      {"was refused, since too many calls wait for a free process",
       "call it less often, or raise `size:` or `max_queue:`"}

  defp explain(:not_started, e),
    do:
      {"runs in its own process, which is not started",
       "add `#{child(e.module)}` to the children of your supervisor"}

  defp explain(:stopped, _),
    do: {"was cut off, because its module was stopped", nil}

  defp explain({:start, why}, _), do: {"could not start its process: #{why}", start_fix(why)}

  defp explain({:reply_too_large, limit}, _),
    do:
      {"answered with more than #{limit} bytes and was stopped",
       "raise `max_reply:`, or return the result in parts"}

  defp explain(:nested, _),
    do:
      {"was called by a function it is waiting for, and has no process left to run it",
       "raise `size:`, or call it after the outer call has returned"}

  defp explain(:too_large, _),
    do: {"got more than 4 GB of arguments", "send it in parts"}

  defp explain({:exit, 96}, _), do: {"broke the protocol with Elixir and was stopped", nil}

  defp explain({:exit, 132}, _),
    do:
      {"crashed (signal 4)",
       "this is an instruction that the processor does not have. If you set BLOOD_CPU or `config :bloodier, cpu:`, leave it out to build for every processor of its kind. It can also be a fault in C code"}

  # 128 and up is the signal that ended it.
  defp explain({:exit, status}, _) when status in [133, 134, 136, 138, 139],
    do:
      {"crashed (signal #{status - 128})",
       "look for recursion that goes too deep, or a fault in C code. Other calls are not affected"}

  defp explain({:exit, status}, _), do: {"ended with status #{status}", nil}

  # What makes the state may need arguments.
  defp child(module) do
    with true <- Code.ensure_loaded?(module) and function_exported?(module, :__bloodier__, 0),
         %{args: [_ | _] = args} <-
           Enum.find(module.__bloodier__().functions, &(&1[:state] == :start)) do
      "{#{inspect(module)}, start: [#{Enum.join(args, ", ")}]}"
    else
      _ -> inspect(module)
    end
  end

  defp start_fix(why) do
    if why =~ "Linux",
      do:
        "use a newer kernel, or `port: [sandbox: false]` to go without the sandbox if you trust the code"
  end
end
