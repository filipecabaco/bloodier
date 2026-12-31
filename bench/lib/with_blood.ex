defmodule Bench.WithBlood do
  use Bloodier, otp_app: :bench

  ~B"""
  pub struct Point { pub x: f64, pub y: f64 }

  pub fn add(a: i64, b: i64) -> i64 { a + b }

  pub fn sum(xs: [f64]) -> f64 {
      let t: f64 = 0.0
      for x in xs { t += x }
      t
  }

  pub fn xor(b: [u8]) -> u8 {
      let t: u8 = 0
      for x in b { t = t ^ x }
      t
  }

  pub fn scale(ps: Vec<Point>, k: f64) -> Vec<Point> {
      let out = Vec.with_capacity<Point>(ps.len())
      for p in ps { out.push(Point { x: p.x * k, y: p.y * k }) }
      out
  }

  pub fn words(text: str) -> Vec<str> { text.split(" ") }

  pub fn upcase(mut text: [u8]) {
      for i in 0..text.len() {
          let b = text[i]
          text[i] = if b >= 97 && b <= 122 { b - 32 } else { b }
      }
  }

  pub fn join(parts: [view str]) -> Vec<u8> {
      let size: u64 = parts.len()
      for p in parts { size += p.len() }
      let out = Vec.with_capacity<u8>(size)
      let first = true
      for p in parts {
          if !first { out.push(44) }
          first = false
          out.push_bytes(p)
      }
      out
  }

  pub fn frequencies(words: [view str]) -> Map<str, u64> {
      let out: Map<str, u64> = Map.new()
      for w in words { out.update_or_insert_str(w, || 1, |mut n| n += 1) }
      out
  }

  pub fn collatz(limit: u64) -> u64 {
      let best: u64 = 0
      for n in 1..=limit {
          let x: u64 = n
          let steps: u64 = 0
          while x != 1 {
              x = if x % 2 == 0 { x / 2 } else { 3 * x + 1 }
              steps += 1
          }
          if steps > best { best = steps }
      }
      best
  }
  """
end
