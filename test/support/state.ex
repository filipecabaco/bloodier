defmodule Bloodier.Keeper do
  use Bloodier, otp_app: :bloodier, port: true, state: :Index

  ~B"""
  pub enum Failed { Empty, Boom }
  pub struct Index { words: Map<str, u64>, loads: u64 }

  /// Makes the state of each process.
  pub fn start(text: str, times: u64) -> Index fails { Failed } {
      if text.len() == 0 { fail Failed.Empty }
      let words: Map<str, u64> = Map.new()
      for w in text.split(" ") { words.update_or_insert_str(w, { => times }, { mut n => n += times }) }
      Index { words: move words, loads: 12 / times }
  }

  /// How often a word occurs.
  pub fn count(i: Index, word: str) -> u64 { i.words.get_view(word) ?? 0 }
  pub fn add(mut i: Index, word: str) -> u64 {
      let n = (i.words.get_view(word) ?? 0) + 1
      i.words.insert(word.clone(), n)
      n
  }
  pub fn each(mut i: Index, f: |str, u64| -> u64) -> u64 {
      let t: u64 = 0
      for k in i.words.keys_view() { t += f(k, i.words.get_view(k) ?? 0) }
      t
  }
  pub fn at(i: Index, xs: [u64], n: u64) -> u64 { xs[n] }
  pub fn twice(n: u64) -> u64 { n * 2 }
  """
end
