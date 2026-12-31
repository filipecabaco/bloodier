# BLOOD_CPU=generic elixir build.exs
# The time from an edit to its result: `mix run` builds the module, loads it and calls it.
# Two projects, each with the same 17 functions of this benchmark and nothing else.
here = __DIR__
root = Path.join(System.tmp_dir!(), "bloodier_build_#{System.pid()}")
{_, 0} = System.cmd("mix", ["deps.get"], cd: here, stderr_to_stdout: true)

projects = [
  blood: %{
    dep: ~s({:bloodier, path: "#{Path.dirname(here)}"}),
    files: ~w(lib/with_blood.ex lib/regex_blood.ex),
    edit: {"lib/with_blood.ex", "{ a + b }", &"{ a + b + #{&1} }"},
    module: "Bench.WithBlood"
  },
  rust: %{
    dep: ~s({:rustler, "~> 0.38"}),
    files:
      ~w(lib/with_rust.ex native/bench_rust/Cargo.toml native/bench_rust/Cargo.lock) ++
        ~w(native/bench_rust/src/lib.rs),
    edit: {"native/bench_rust/src/lib.rs", "    a + b\n", &"    a + b + #{&1}\n"},
    module: "Bench.WithRust"
  }
]

run = fn dir, module, env ->
  {us, {out, status}} =
    :timer.tc(fn ->
      System.cmd("mix", ["run", "-e", "IO.puts([10, to_string(#{module}.add(1, 2))])"],
        cd: dir,
        env: [{"MIX_ENV", "prod"} | env],
        stderr_to_stdout: true
      )
    end)

  if status != 0, do: raise(out)
  {us / 1_000_000, out |> String.split("\n", trim: true) |> List.last()}
end

try do
  for {name, p} <- projects do
    dir = Path.join(root, "#{name}")

    for file <- p.files do
      to = Path.join(dir, file)
      File.mkdir_p!(Path.dirname(to))
      File.cp!(Path.join(here, file), to)
    end

    File.cp!(Path.join(here, "mix.lock"), Path.join(dir, "mix.lock"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Build.MixProject do
      use Mix.Project
      def project do
        [app: :bench, version: "0.1.0", deps_path: "#{here}/deps", deps: [#{p.dep}]]
      end
    end
    """)

    # The Elixir code of either library is not what this measures.
    {_, 0} =
      System.cmd("mix", ["do", "deps.get", "+", "deps.compile"],
        cd: dir,
        env: [{"MIX_ENV", "prod"}],
        stderr_to_stdout: true
      )
  end

  for {name, p} <- projects do
    dir = Path.join(root, "#{name}")
    # From nothing, so without what the Blood compiler kept from other projects.
    {s, "3"} = run.(dir, p.module, [{"BLOOD_OBJ_CACHE", "0"}])
    libraries = Path.wildcard("#{dir}/_build/prod/lib/bench/priv/native/*.so")
    size = libraries |> Enum.map(&File.stat!(&1).size) |> Enum.sum()

    IO.puts("#{name}: first build #{Float.round(s, 2)} s, #{Float.round(size / 1.0e6, 2)} MB")
  end

  times =
    for i <- 1..7, {name, %{edit: {file, from, to}} = p} <- projects do
      source = File.read!(Path.join(here, file))
      if not String.contains?(source, from), do: raise("nothing to edit in #{file}")
      dir = Path.join(root, "#{name}")
      File.write!(Path.join(dir, file), String.replace(source, from, to.(i)))
      {s, result} = run.(dir, p.module, [])
      if result != "#{3 + i}", do: raise("#{name} ran an old build: #{result}")
      {name, s}
    end

  same =
    for _ <- 1..5, {name, p} <- projects do
      {s, _} = run.(Path.join(root, "#{name}"), p.module, [])
      {name, s}
    end

  median = fn times, name ->
    all = times |> Keyword.get_values(name) |> Enum.sort()
    Float.round(Enum.at(all, div(length(all), 2)), 2)
  end

  for {name, _} <- projects do
    IO.puts(
      "#{name}: edit to result #{median.(times, name)} s, with nothing to build #{median.(same, name)} s"
    )
  end
after
  File.rm_rf!(root)
end
