# The same code as a NIF and in a process of its own.
for {name, opts} <- [{Bloodier.Calls, []}, {Bloodier.Port.Calls, [port: [size: 2]]}] do
  defmodule name do
    use Bloodier, [otp_app: :bloodier] ++ opts

    ~B"""
    pub enum Stop { Early(i64) }
    pub struct Item { env: str, n: i64 }

    pub fn sum(xs: [i64], f: i64 -> i64) -> i64 {
        let t: i64 = 0
        for x in xs { t += f(x) }
        t
    }
    pub fn keep(xs: Vec<str>, f: |str| -> bool) -> Vec<str> { [x.clone() for x in xs if f(x)] }
    pub fn each(n: i64, f: |i64, str| -> ()) { for i in 0..n { f(i, "item ${i}") } }
    pub fn ask(f: || -> Option<Item>) -> i64 { if f() is .Some(i) { i.n } else { 0 } }
    pub fn items(n: i64, f: |[Item], Map<str, f64>| -> Vec<Item>) -> Vec<Item> {
        let given: Vec<Item> = [Item { env: "e${i}", n: i } for i in 0..n]
        let m: Map<str, f64> = Map.new()
        m.insert("half", 0.5)
        f(given, m)
    }
    pub fn fold(xs: [i64], start: i64, f: (i64, i64) -> i64, done: |i64| -> bool) -> i64 fails { Stop } {
        let acc = start
        for x in xs {
            acc = f(acc, x)
            if done(acc) { fail Stop.Early(acc) }
        }
        acc
    }
    pub fn bytes(data: [u8], size: u64, f: |[u8]| -> Vec<u8>) -> Vec<u8> {
        let out: Vec<u8> = []
        let at: u64 = 0
        while at < data.len() {
            out.append_move(f(data[at..std.num.min(at + size, data.len())]))
            at += size
        }
        out
    }
    pub fn divide(a: f64, b: f64, f: |f64| -> ()) { f(a / b) }
    pub fn trap(xs: [i64], f: i64 -> i64) -> i64 { xs[f(0).to_u64()] }
    """
  end
end
