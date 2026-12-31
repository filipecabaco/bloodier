defmodule MyApp.Shout do
  use Bloodier.Program, otp_app: :bloodier

  ~B"""
  pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError, std.Malformed, std.io.TooLong } {
      let lines = std.io.StdinLineReader.new(std.io.Options.default())
      let out = std.io.StdoutWriter.new()
      while lines.next_line()? is .Some(line) {
          out.write_str(std.text.upper(line))?
          out.write_byte(10)?
      }
      std.io.StdoutWriter.finish(move out)?
  }
  """
end

defmodule MyApp.Sort do
  use Bloodier.Program, otp_app: :bloodier, path: "/usr/bin/sort"
end
