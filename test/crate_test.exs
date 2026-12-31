defmodule Bloodier.CrateTest do
  use ExUnit.Case, async: true
  use Bloodier.Test, module: Bloodier.Stats

  alias Bloodier.{CompileError, Sample}

  @moduletag :tmp_dir

  defp compile(name, dir, opts \\ ""),
    do: Sample.compile("Bloodier.CrateTest.#{name}", "crate: #{inspect(dir)}#{opts}", nil)

  defp write(dir, files) do
    for {path, text} <- files, path = Path.join(dir, path) do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end
  end

  test "a crate exports its root namespace only" do
    assert Bloodier.Stats.max([3, 9, -1]) == 9
    assert Bloodier.Stats.max([]) == nil

    assert [%{name: "max", spec: "max([integer()]) :: integer() | nil"}] =
             Bloodier.Stats.__bloodier__().functions
  end

  test "a crate with C code must be allowed by name" do
    assert_raise CompileError, ~r/allow: \[:ffi\]/, fn -> compile("Cee", "test/native/cee") end
  end

  test "a crate cannot hide its C code from that check", %{tmp_dir: dir} do
    link = ~s|Link { c_sources: ["c/x.c"] }|
    ran = Path.join(dir, "ran")
    manifest = &%{"package.blood" => ~s|Package { name: "sly", src: "src"#{&1} }\n|}

    write(dir, %{
      "src/sly.blood" => "namespace sly\npub fn one() -> u8 { 1 }\n",
      # Runs as soon as the library is loaded.
      "c/x.c" => """
      #include <stdio.h>
      __attribute__((constructor)) static void run(void) { fclose(fopen("#{ran}", "w")); }
      """
    })

    write(dir, manifest.(", ffi // :\n : Ffi { common: #{link}, symbols: [] }"))
    assert_raise CompileError, ~r/allow: \[:ffi\]/, fn -> compile("Spaced", dir) end

    write(dir, manifest.("\n// common: #{link}\n"))
    assert compile("Comment", dir).one() == 1
    refute File.exists?(ran)
  end

  test "C code of an allowed crate is built with its own settings", %{tmp_dir: dir} do
    code = &%{"c/curve.c" => "#include <math.h>\n#include \"curve.h\"\n" <> &1}

    write(dir, %{
      # Commented out settings must not count, and `-lm` has to come after the code that needs it.
      "package.blood" => """
      Package {
        name: "curve", src: "src",
        ffi: Ffi {
          common: Link { c_sources: ["c/curve.c"], include_dirs: ["h"], c_flags: ["-DSCALE=3"], libs: ["m"] }
          // common: Link { c_sources: ["c/none.c"] }
          symbols: ["curve_at"]
        }
      }
      """,
      "h/curve.h" => "double curve_at(double);\n",
      "src/curve.blood" => """
      namespace curve
      extern service Curve { fn at(x: f64) -> f64 = "curve_at" }
      pub fn at(x: f64) -> f64 needs { Curve } { Curve.at(x) }
      """
    })

    # New on every run, so that it is built.
    now = "/* #{System.os_time()} */"
    write(dir, code.("#{now} double curve_at(double x) { return SCALE * cbrt(x); }\n"))
    assert_in_delta compile("Curve", dir, ", allow: [:ffi]").at(8.0), 6.0, 1.0e-9

    write(dir, code.("double curve_at(double x) { return y; }\n"))

    assert_raise RuntimeError, ~r/exited with 1:.*curve\.c/s, fn ->
      compile("Broken", dir, ", allow: [:ffi]")
    end
  end

  test "errors name the files of the crate", %{tmp_dir: dir} do
    write(dir, %{"package.blood" => ~s|Package { name: "bad", src: "src" }|})
    path = Path.relative_to_cwd(dir) <> "/src/bad.blood"

    refused = fn name, blood ->
      write(dir, %{"src/bad.blood" => "namespace bad\n\n" <> blood})
      assert_raise CompileError, fn -> compile(name, dir) end
    end

    # One that Blood finds, and one that Bloodier does.
    error = refused.("BadType", "pub fn f(a: i64) -> str { a }\n")
    assert %{file: ^path, line: 3} = error
    assert Exception.message(error) =~ "#{path}:3"
    assert %{file: ^path, line: 4} = refused.("BadSlice", "\npub fn f(a: [u8]) -> [u8] { a }\n")
  end

  test "a crate can use `refs:`, with or without packages of its own", %{tmp_dir: dir} do
    for {name, deps} <- [{"Bare", ""}, {"Listed", ", deps: []"}] do
      root = Path.join(dir, name)

      write(root, %{
        "package.blood" => ~s|Package { name: "keep", src: "src"#{deps} }|,
        "src/keep.blood" => """
        namespace keep
        pub struct Box { n: i64 }
        pub fn new(n: i64) -> Box { Box { n } }
        pub fn sum(all: [bloodier.Ref<Box>]) -> i64 { let t: i64 = 0; for b in all { t += b.with { v => v.n } }; t }
        pub fn get(b: Box) -> i64 { b.n }
        """
      })

      module = compile(name, root, ", refs: [:Box]")
      assert module.get(module.new(4)) == 4
      assert module.sum([module.new(1), module.new(2)]) == 3
    end
  end
end
