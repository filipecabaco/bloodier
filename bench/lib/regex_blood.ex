defmodule Bench.RegexBlood do
  use Bloodier, otp_app: :bench, deps: ["regex"], refs: ["regex.Matcher", :Table, :Counter]

  ~B"""
  pub fn count(pattern: str, text: [u8]) -> u64 fails { regex.Refused } {
      let m = regex.Matcher.compile(pattern, regex.CompileOptions {})?
      regex.find_all_bytes(m, text).len()
  }

  pub fn compile(pattern: str) -> regex.Matcher fails { regex.Refused } {
      regex.Matcher.compile(pattern, regex.CompileOptions {})?
  }
  pub fn matches(m: regex.Matcher, text: [u8]) -> u64 { regex.find_all_bytes(m, text).len() }

  pub struct Table { rows: Map<str, u64> }
  pub fn table(words: [str]) -> Table {
      let rows: Map<str, u64> = Map.new()
      let i: u64 = 0
      for w in words {
          rows.insert(w.clone(), i)
          i += 1
      }
      Table { rows: rows }
  }
  pub fn lookup(t: Table, word: str) -> Option<u64> {
      if t.rows.get_view(word) is .Some(v) { return .Some(v) }
      .None
  }

  pub struct Counter { n: i64 }
  pub fn counter() -> Counter { Counter { n: 0 } }
  pub fn bump(mut c: Counter, by: i64) -> i64 {
      c.n += by
      c.n
  }
  """
end
