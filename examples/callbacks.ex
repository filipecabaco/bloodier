defmodule MyApp.Rows do
  use Bloodier, otp_app: :bloodier

  ~B"""
  pub enum Stop { TooLong(u64) }

  /// Splits lines into fields, and calls `each` with every row.
  pub fn each_row(text: str, each: (u64, [str]) -> bool) -> u64 fails { Stop } {
      let sent: u64 = 0
      for line in text.split("\n") {
          if line.len() > 1000 { fail Stop.TooLong(sent + 1) }
          sent += 1
          let row = line.split(",")
          if !each(sent, row) { return sent }
      }
      sent
  }
  """
end
