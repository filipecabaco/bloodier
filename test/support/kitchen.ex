defmodule Bloodier.Kitchen do
  defmodule Point do
    defstruct [:x, :y]
  end

  use Bloodier,
    otp_app: :bloodier,
    structs: [Point: Bloodier.Kitchen.Point],
    nifs: [spin: [max_steps: 100_000], slow_sum: [schedule: :dirty_cpu]]

  ~B"""
  pub struct Point { pub x: f64, pub y: f64 }
  pub struct User { pub name: str, pub age: u8, pub tags: Vec<str>, pub at: Option<Point> }
  pub enum Shape { Dot, Circle(f64), Rect { w: i64, h: i64 } }
  pub enum MeanError { Empty, TooMany(u64) }

  /// Adds two numbers.
  pub fn add(a: i64, b: i64) -> i64 { a + b }

  /// The mean of a list of numbers.
  pub fn mean(xs: [f64]) -> f64 fails { MeanError } {
      if xs.len() == 0 { fail MeanError.Empty }
      if xs.len() > 3 { fail MeanError.TooMany(xs.len()) }
      let total: f64 = 0.0
      for x in xs { total += x }
      total / xs.len().to_f64()
  }

  test "mean of two" { assert mean([1.0, 3.0])? == 2.0 }
  """

  ~B"""
  pub fn shift(p: Point, dx: Option<f64>) -> Point { Point { x: p.x + (dx ?? 1.0), y: p.y } }
  pub fn area(s: Shape) -> f64 {
      match s { .Dot => 0.0, .Circle(r) => r * r, .Rect { w, h } => (w * h).to_f64() }
  }
  pub fn shapes() -> Vec<Shape> { [.Dot, .Circle(1.5), .Rect { w: 2, h: 3 }] }
  pub fn birthday(u: User) -> User {
      User { name: u.name.clone(), age: u.age + 1, tags: u.tags.clone(), at: u.at.clone() }
  }
  pub fn reverse(b: [u8]) -> Vec<u8> {
      let out = Vec.with_capacity<u8>(b.len())
      let i = b.len()
      while i > 0 {
          i -= 1
          out.push(b[i])
      }
      out
  }
  pub fn greet(name: str) -> str { "hello, ${name}" }
  pub fn negate(b: bool) -> bool { !b }
  pub fn swap(t: (i32, str)) -> (str, i32) { (t.1.clone(), t.0) }
  pub fn double_all(m: Map<str, u32>) -> Map<str, u32> {
      let out: Map<str, u32> = Map.new()
      for k in m.keys_view() {
          if m.lookup(k) is .Some(v) { out.insert(k.clone(), v * 2) }
      }
      out
  }
  pub fn at(xs: [u64], i: u64) -> u64 { xs[i] }
  pub fn half(x: f32) -> f32 { x / 2.0 }
  pub fn divide(a: f64, b: f64) -> f64 { a / b }
  pub fn spin(n: u64) -> u64 {
      let t: u64 = 0
      for i in 0..n { t = t ^ (i * 3) }
      t
  }
  pub fn slow_sum(move xs: Vec<i64>) -> i64 {
      let t: i64 = 0
      for x in xs { t += x }
      t
  }
  pub fn nothing() -> () { }
  pub fn invert(mut data: [u8]) { for i in 0..data.len() { data[i] = data[i] ^ 255 } }
  pub fn doubled(mut xs: [f64]) { for i in 0..xs.len() { xs[i] = xs[i] * 2.0 } }
  pub fn set(mut data: [u8], i: u64) fails { MeanError } {
      if data.len() == 0 { fail MeanError.Empty }
      data[i] = 0
  }
  pub fn split(s: str) -> Vec<str> { s.split(",") }
  pub fn chunks(b: [u8], n: u64) -> Vec<Vec<u8>> {
      let out: Vec<Vec<u8>> = []
      let i: u64 = 0
      while i < b.len() {
          let end = if i + n < b.len() { i + n } else { b.len() }
          out.push(b[i..end].to_vec())
          i = end
      }
      out
  }
  pub fn sizes(parts: Vec<str>) -> Map<str, u64> {
      let out: Map<str, u64> = Map.new()
      for p in parts { out.insert(p.clone(), p.len()) }
      out
  }
  pub fn longest(words: [view str]) -> str {
      let best: u64 = 0
      for i in 0..words.len() { if words[i].len() > words[best].len() { best = i } }
      if words.len() == 0 { "" } else { words[best].to_owned() }
  }
  pub fn word(words: [view str], i: u64) -> str { words[i].to_owned() }
  pub fn numbers(a: [u16], b: [i8]) -> (Vec<u16>, Vec<i8>) { (a.to_vec(), b.to_vec()) }
  pub fn rows(m: Vec<Vec<f64>>) -> Vec<f64> {
      let out: Vec<f64> = []
      for r in m {
          let t: f64 = 0.0
          for x in r { t += x }
          out.push(t)
      }
      out
  }
  pub fn ratios(xs: [f64], by: f64) -> Vec<f64> {
      let out: Vec<f64> = []
      for x in xs { out.push(x / by) }
      out
  }
  pub fn trap_after(xs: [i64]) -> i64 {
      let t: i64 = 0
      for x in xs { t += x }
      t
  }
  """
end
