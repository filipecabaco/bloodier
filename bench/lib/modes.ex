# What each way to run Blood costs, by itself.
for {name, opts} <- [
      {Bench.Modes.Nif, [nifs: [xor: [schedule: {:dirty_cpu, above: 16_384}]]]},
      {Bench.Modes.Port, [port: true]}
    ] do
  defmodule name do
    use Bloodier, [otp_app: :bench, allow: [:threads]] ++ opts

    ~B"""
    pub fn add(a: i64, b: i64) -> i64 { a + b }
    pub fn size(data: [u8]) -> u64 { data.len() }
    // Input of any size. Only a large one has to leave the normal scheduler.
    pub fn xor(data: [u8]) -> u8 {
        let t: u8 = 0
        for b in data { t = t ^ b }
        t
    }
    pub fn each(n: i64, f: i64 -> i64) -> i64 {
        let t: i64 = 0
        for i in 0..n { t += f(i) }
        t
    }

    fn steps(n: u64) -> u64 {
        let x = n
        let steps: u64 = 0
        while x != 1 {
            x = if x % 2 == 0 { x / 2 } else { 3 * x + 1 }
            steps += 1
        }
        steps
    }
    pub fn one_thread(ns: [u64]) -> u64 {
        let t: u64 = 0
        for n in ns { t += steps(n) }
        t
    }
    pub fn many_threads(ns: [u64]) -> u64 needs { std.tasks.Tasks } {
        let t: u64 = 0
        for s in std.tasks.par_map_dynamic(ns, 1024, |n| { steps(n) }) { t += s }
        t
    }
    """
  end
end
