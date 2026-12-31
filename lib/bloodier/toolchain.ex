defmodule Bloodier.Toolchain do
  @moduledoc false
  # Finds and runs `blood`, the C compiler and, for other platforms, `zig`.

  @targets %{
    "aarch64-macos" => %{blood: "macos-arm64", zig: nil},
    "x86_64-linux-gnu" => %{blood: "linux-x64", zig: "x86_64-linux-gnu.2.28"},
    "aarch64-linux-gnu" => %{blood: "linux-arm64", zig: "aarch64-linux-gnu.2.28"},
    "x86_64-linux-musl" => %{blood: "x86_64-unknown-linux-musl", zig: "x86_64-linux-musl"},
    "aarch64-linux-musl" => %{blood: "aarch64-unknown-linux-musl", zig: "aarch64-linux-musl"}
  }

  # What the generated code and the tests were checked with.
  @tested "0.0.28"

  def targets, do: @targets |> Map.keys() |> Enum.sort()

  def target!(name) do
    Map.get(@targets, name) ||
      raise ArgumentError,
            "unknown target #{inspect(name)}, expected one of: #{Enum.join(targets(), ", ")}"
  end

  @doc "The target of the running VM, or `{:unsupported, arch}`."
  def host(arch \\ List.to_string(:erlang.system_info(:system_architecture))) do
    cpu =
      cond do
        arch =~ ~r/^(aarch64|arm64)/ -> "aarch64"
        arch =~ ~r/^(x86_64|amd64)/ -> "x86_64"
        true -> nil
      end

    cond do
      cpu == nil -> {:unsupported, arch}
      arch =~ "darwin" and cpu == "aarch64" -> "aarch64-macos"
      arch =~ "linux" and arch =~ "musl" -> "#{cpu}-linux-musl"
      arch =~ "linux" -> "#{cpu}-linux-gnu"
      true -> {:unsupported, arch}
    end
  end

  def host! do
    with {:unsupported, arch} <- host(), do: unsupported!(arch)
  end

  @doc """
  The target to compile for: this machine, or the one that Nerves and others name with
  `TARGET_ARCH`, `TARGET_OS` and `TARGET_ABI`.
  """
  def target do
    case Enum.map(~w(TARGET_ARCH TARGET_OS TARGET_ABI), &System.get_env/1) do
      [arch, os, abi] when is_binary(arch) and is_binary(os) and is_binary(abi) ->
        name = if os == "linux", do: "#{arch}-#{os}-#{abi}", else: "#{arch}-#{os}"
        if is_map_key(@targets, name), do: name, else: {:unsupported, name}

      _ ->
        host()
    end
  end

  def target! do
    with {:unsupported, name} <- target(), do: unsupported!(name)
  end

  defp unsupported!(name),
    do:
      raise(
        "Blood cannot compile for #{name}, so this module cannot run there. " <>
          "It can for: #{Enum.join(targets(), ", ")}"
      )

  @doc """
  The processor to compile for. Blood's own default is the one it runs on, and then the
  library stops with an illegal instruction on an older one.
  """
  def cpu(%{release?: true}), do: "generic"
  def cpu(_), do: System.get_env("BLOOD_CPU") || Application.get_env(:bloodier, :cpu, "generic")

  def blood do
    named = System.get_env("BLOODIER_BLOOD")

    if named && not File.exists?(named),
      do: raise("BLOODIER_BLOOD is #{named}, and there is no such file")

    candidates = [
      named,
      Application.get_env(:bloodier, :blood),
      System.find_executable("blood"),
      "HOME" |> System.get_env("~") |> Path.join(".blood/bin/blood") |> Path.expand()
    ]

    Enum.find(candidates, &(&1 && File.exists?(&1))) ||
      raise """
      Bloodier needs the Blood compiler to build this NIF, and found none.

      Install it with:  curl -fsSL https://blood-lang.org/install.sh | sh
      or set BLOODIER_BLOOD to the path of the `blood` executable.
      """
  end

  @doc "The version of `blood`, asked for once as long as the program stays the same."
  def blood_version do
    path = blood()
    key = {__MODULE__, path, File.stat!(path)}

    with nil <- :persistent_term.get(key, nil) do
      version = ask_version(path)
      :persistent_term.put(key, version)
      version
    end
  end

  defp ask_version(path) do
    {out, status} =
      try do
        System.cmd(path, ["--version"], stderr_to_stdout: true)
      rescue
        e in ErlangError -> {"it cannot be started (#{inspect(e.original)})", 1}
      end

    case Regex.run(~r/^blood (\S+)/, out) do
      [_, version] ->
        untested(version)
        version

      nil ->
        raise """
        #{path} does not run here: #{if out == "", do: "it ended with status #{status}", else: String.trim(out)}

        Blood's Linux builds need glibc. On Alpine add it with `apk add gcompat`, or build
        on a Debian image.
        """
    end
  end

  # Blood is young, and its versions differ. Once per VM is enough.
  defp untested(@tested), do: :ok

  defp untested(version) do
    if not :persistent_term.get({__MODULE__, version}, false) do
      :persistent_term.put({__MODULE__, version}, true)

      IO.warn(
        "Bloodier was tested with Blood #{@tested} and found #{version}. If something fails to build, try that version first",
        []
      )
    end
  end

  @doc "Runs `blood` in the staged workspace, returning `{output, status}`."
  def run_blood(dir, args, env \\ []), do: run_blood(dir, args, env, 5)

  # Blood drops a command when a newer one starts on the same code, as when an editor and
  # `mix` compile at once. Nothing is wrong then, so it gets another try.
  defp run_blood(dir, args, env, tries) do
    {out, _} = answer = System.cmd(blood(), args, cd: dir, stderr_to_stdout: true, env: env)

    if tries > 1 and out =~ "source was superseded by a newer owner" do
      Process.sleep(100 + :rand.uniform(400))
      run_blood(dir, args, env, tries - 1)
    else
      answer
    end
  end

  @doc "Runs `blood --json` and decodes its one-line answer."
  def blood_json!(dir, args) do
    {out, _} = run_blood(dir, ["--json" | args])

    case out |> String.split("\n") |> Enum.find(&String.starts_with?(&1, "{")) do
      nil -> raise "blood #{Enum.join(args, " ")} gave no JSON:\n#{out}"
      line -> JSON.decode!(line)
    end
  end

  def zig do
    System.get_env("BLOODIER_ZIG") || System.find_executable("zig") ||
      raise "building for another platform needs `zig` on PATH, or BLOODIER_ZIG set to its path"
  end
end
