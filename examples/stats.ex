defmodule MyApp.Stats do
  use Bloodier, otp_app: :bloodier, max_steps: 1_000_000

  ~B"""
  pub enum StatsError { Empty }

  pub struct Summary { pub mean: f64, pub max: f64 }

  /// The mean and the largest value of a list.
  pub fn summary(xs: [f64]) -> Summary fails { StatsError } {
      if xs.len() == 0 { fail StatsError.Empty }
      let total: f64 = 0.0
      let max = xs[0]
      for x in xs {
          total += x
          if x > max { max = x }
      }
      Summary { mean: total / xs.len().to_f64(), max: max }
  }

  pub fn at(xs: [f64], i: u64) -> f64 { xs[i] }

  /// Counts the steps until n reaches 1. For n = 0 it never does.
  pub fn collatz(n: u64) -> u64 {
      let x = n
      let steps: u64 = 0
      while x != 1 {
          x = if x % 2 == 0 { x / 2 } else { 3 * x + 1 }
          steps += 1
      }
      steps
  }

  test "collatz of 27" { assert collatz(27) == 111 }
  """
end
