defmodule Bench.WithRust do
  use Rustler, otp_app: :bench, crate: "bench_rust"

  def add(_a, _b), do: :erlang.nif_error(:nif_not_loaded)
  def sum(_xs), do: :erlang.nif_error(:nif_not_loaded)
  def xor(_b), do: :erlang.nif_error(:nif_not_loaded)
  def scale(_ps, _k), do: :erlang.nif_error(:nif_not_loaded)
  def collatz(_limit), do: :erlang.nif_error(:nif_not_loaded)
  def words(_text), do: :erlang.nif_error(:nif_not_loaded)
  def upcase(_text), do: :erlang.nif_error(:nif_not_loaded)
  def join(_parts), do: :erlang.nif_error(:nif_not_loaded)
  def frequencies(_words), do: :erlang.nif_error(:nif_not_loaded)
  def count(_pattern, _text), do: :erlang.nif_error(:nif_not_loaded)
  def compile(_pattern), do: :erlang.nif_error(:nif_not_loaded)
  def matches(_re, _text), do: :erlang.nif_error(:nif_not_loaded)
  def table(_words), do: :erlang.nif_error(:nif_not_loaded)
  def lookup(_table, _word), do: :erlang.nif_error(:nif_not_loaded)
  def counter(), do: :erlang.nif_error(:nif_not_loaded)
  def bump(_counter, _by), do: :erlang.nif_error(:nif_not_loaded)
end
