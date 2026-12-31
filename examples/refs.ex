defmodule MyApp.Index do
  use Bloodier, otp_app: :bloodier, refs: [:Words]

  ~B"""
  pub struct Words { all: Map<str, u64> }

  /// One reference per document.
  pub fn build(texts: [str]) -> Vec<Words> {
      [Words { all: count(t) } for t in texts]
  }

  fn count(text: str) -> Map<str, u64> {
      let out: Map<str, u64> = Map.new()
      for w in text.split(" ") { out.update_or_insert_str(w, { => 1 }, { mut n => n += 1 }) }
      out
  }

  pub fn total(docs: [bloodier.Ref<Words>], word: str) -> u64 {
      let n: u64 = 0
      for d in docs { n += d.with { w => w.all.get_view(word) ?? 0 } }
      n
  }
  """
end
