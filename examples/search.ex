defmodule MyApp.Search do
  use Bloodier, otp_app: :bloodier, deps: ["regex"], refs: ["regex.Matcher"]

  ~B"""
  /// Compiles a pattern once, to use as often as you like.
  pub fn compile(pattern: str) -> regex.Matcher fails { regex.Refused } {
      regex.Matcher.compile(pattern, regex.CompileOptions {})?
  }

  /// How many times the pattern matches.
  pub fn count(m: regex.Matcher, text: [u8]) -> u64 { regex.find_all_bytes(m, text).len() }
  """
end
