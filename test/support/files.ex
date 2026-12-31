defmodule Bloodier.Files do
  use Bloodier, otp_app: :bloodier, allow: [:fs]

  ~B"""
  pub fn read(path: str) -> str needs { std.sys.Fs } fails { std.sys.IoError, std.Malformed } {
      std.sys.Fs.read_text(path)?
  }
  """
end
