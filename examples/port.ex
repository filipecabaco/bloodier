defmodule MyApp.Parser do
  use Bloodier, otp_app: :bloodier, port: [size: 2, timeout: 200]

  ~B"""
  pub fn sum(xs: [i64]) -> i64 {
      let total: i64 = 0
      for x in xs { total += x }
      total
  }

  /// Never ends when n is 0.
  pub fn collatz(n: u64) -> u64 {
      let x = n
      let steps: u64 = 0
      while x != 1 {
          x = if x % 2 == 0 { x / 2 } else { 3 * x + 1 }
          steps += 1
      }
      steps
  }

  pub fn depth(xs: [i64], i: u64) -> i64 { xs[i % xs.len()] + depth(xs, i + 1) }
  """
end
