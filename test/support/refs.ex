defmodule Bloodier.Refs do
  use Bloodier, otp_app: :bloodier, refs: ["Table", :Words], nifs: [slow: [schedule: :dirty_cpu]]

  ~B"""
  pub enum TableError { Missing, Negative(i64) }

  pub struct Table { rows: Map<str, i64> }
  pub fn table() -> Table { Table { rows: Map.new() } }
  pub fn put(mut t: Table, key: str, value: i64) { t.rows.insert(key.clone(), value) }
  pub fn get(t: Table, key: str) -> i64 fails { TableError } {
      if t.rows.get_view(key) is .Some(v) { return v }
      fail TableError.Missing
  }
  pub fn size(t: Table) -> u64 { t.rows.len() }
  pub fn add(mut t: Table, key: str, by: i64) -> i64 fails { TableError } {
      if by < 0 { fail TableError.Negative(by) }
      let sum = (t.rows.get_view(key) ?? 0) + by
      t.rows.insert(key.clone(), sum)
      sum
  }
  pub fn merge(mut into: Table, from: Table) -> u64 {
      for k in from.rows.keys_view() { into.rows.insert(k.clone(), from.rows.get_view(k) ?? 0) }
      into.rows.len()
  }

  pub struct Words { all: Vec<str> }
  pub fn words(text: str, min: u64) -> Words fails { TableError } {
      if min > 100 { fail TableError.Missing }
      Words { all: [w.clone() for w in text.split(" ") if w.len() >= min] }
  }
  pub fn nth(w: Words, i: u64) -> str { w.all[i].clone() }
  pub fn count(w: Words) -> u64 { w.all.len() }
  pub fn both(a: Words, b: Words, sep: str) -> (u64, str) { (a.all.len() + b.all.len(), sep.clone()) }
  pub fn wreck(mut t: Table, d: i64) -> i64 { 10 / d + (t.rows.get_view("a") ?? 0) }
  pub fn split(text: str) -> Vec<Words> {
      [Words { all: [w.clone() for w in line.split(" ")] } for line in text.split("\n")]
  }
  pub fn longest(ws: [bloodier.Ref<Words>]) -> Option<bloodier.Ref<Words>> {
      let best: Option<bloodier.Ref<Words>> = .None
      let most: u64 = 0
      for w in ws {
          let n = w.with { v => v.all.len() }
          if n > most {
              most = n
              best = .Some(w)
          }
      }
      best
  }

  pub struct Shelf { env: str, table: Table, more: Map<str, Table>, pair: (i64, Table) }
  pub enum Found { Nothing, One(Table), Many { left: Table, right: Option<Table> } }
  pub fn shelf(name: str) -> Shelf {
      let more: Map<str, Table> = Map.new()
      more.insert("a", table())
      more.insert("b", table())
      Shelf { env: name.clone(), table: table(), more: move more, pair: (7, table()) }
  }
  pub fn found(n: i64) -> Result<Found, str> {
      if n == 0 { return .Ok(.Nothing) }
      if n == 1 { return .Ok(.One(table())) }
      if n == 2 { return .Ok(.Many { left: table(), right: .None }) }
      .Err("too many")
  }
  pub struct Order { to: bloodier.RefMut<Table>, key: str, by: i64 }
  pub fn apply(orders: [Order]) -> i64 fails { TableError } {
      let total: i64 = 0
      for o in orders { total += o.to.with { mut t => add(mut t, o.key, o.by)? }? }
      total
  }
  pub fn sizes(by_name: Map<str, bloodier.RefMut<Table>>) -> Map<str, u64> {
      let out: Map<str, u64> = Map.new()
      by_name.for_each { k, r => out.insert(k.clone(), r.with { mut t => t.rows.len() }) }
      out
  }
  pub fn onto(mut into: Table, from: [bloodier.RefMut<Table>]) {
      for r in from { r.with { mut t => { merge(mut into, t); } } }
  }

  pub fn slow(w: Words, rounds: u64) -> u64 {
      let t: u64 = 0
      for i in 0..rounds { t = t ^ (w.all[i % w.all.len()].len() + i) }
      t
  }
  """
end
