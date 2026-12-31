defmodule MyApp.Dictionary do
  # Where it is started, `files:` can name the one file that it may open.
  use Bloodier, otp_app: :bloodier, allow: [:fs], port: [size: 4], state: :Dictionary

  ~B"""
  pub struct Dictionary { lines: Map<str, u64> }

  /// Runs once in each process, and its result stays there.
  pub fn load(path: str) -> Dictionary needs { std.sys.Fs } fails { std.sys.IoError, std.Malformed } {
      let text = std.sys.Fs.read_text(path)?
      let lines: Map<str, u64> = Map.new()
      let n: u64 = 0
      for word in text.split("\n") {
          n += 1
          lines.insert(word.clone(), n)
      }
      Dictionary { lines: move lines }
  }

  /// The line a word is on, or 0.
  pub fn line(d: Dictionary, word: str) -> u64 { d.lines.get_view(word) ?? 0 }

  /// Traps when a word is missing.
  pub fn between(d: Dictionary, a: str, b: str) -> u64 { line(d, b) - line(d, a) }
  """
end
