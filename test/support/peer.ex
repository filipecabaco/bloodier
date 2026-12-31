defmodule Bloodier.Peer do
  # A node of a cluster that is written in Blood, for `cluster_test.exs`.
  use Bloodier.Program,
    otp_app: :bloodier,
    deps: ["erl_dist"],
    allow: [:net, :process, :env, :clock, :random, :threads, :fs, :stdio]

  ~B"""
  fn said(e: erl_dist.DistError) -> erl_dist.Term { erl_dist.tuple([erl_dist.atom("error"), erl_dist.text("$e")]) }

  fn pids(of: Vec<erl_dist.Process>) -> erl_dist.Term { erl_dist.list(of.map({ p => p.term() })) }

  fn answer(n: erl_dist.Node, m: erl_dist.Mailbox, mut tell: Vec<erl_dist.Process>, request: erl_dist.Term) -> erl_dist.Term
      needs { std.sys.Clock } {
      if request.is_atom("pid") { return m.pid() }
      if request.is_atom("nodes") { return erl_dist.list(n.nodes().map({ s => erl_dist.atom(s) })) }
      if request.as_tuple(2) is .Some(r) {
          if r[0].is_atom("echo") { return r[1].clone() }
          if r[0].is_atom("events") { if erl_dist.Process.of(r[1]) is .Some(p) {
              tell.push(p.clone())
              n.watch_nodes(m)
              return erl_dist.atom("ok")
          } }
          if r[0].is_atom("watch") { if erl_dist.Process.of(r[1]) is .Some(p) {
              return try { .Ref(n.monitor(m, p)?) } catch { e => said(e) }
          } }
      }
      // {:pg, what, scope, group}
    if request.as_tuple(4) is .Some(r) { if r[0].is_atom("pg") { if r[1] is .Atom(what) { if r[2] is .Atom(scope) {
        return try {
            match what {
                "start" => { n.start_scope(scope)?; erl_dist.atom("ok") }
                "join" => { n.join(scope, r[3], m)?; erl_dist.atom("ok") }
                "leave" => { n.leave(scope, r[3], m)?; erl_dist.atom("ok") }
                "greet" => {
                    let there = n.members(scope, r[3])?
                    for p in there { let _ = try n.send(p, erl_dist.atom("hello_group")) }
                    .Int(there.len().to_i64())
                }
                "members" => pids(n.members(scope, r[3])?)
                "local_members" => pids(n.local_members(scope, r[3])?)
                "groups" => erl_dist.list(n.groups(scope)?)
                "local_groups" => erl_dist.list(n.local_groups(scope)?)
                "monitor" => {
                    let now = n.monitor_group(m, scope, r[3])?
                    erl_dist.tuple([.Ref(now.0.clone()), pids(now.1)])
                }
                "monitor_scope" => {
                    let now = n.monitor_scope(m, scope)?
                    erl_dist.tuple([.Ref(now.0.clone()), .Map(now.1.map({ g => (g.0.clone(), pids(g.1)) }))])
                }
                "demonitor" => if r[3] is .Ref(x) { erl_dist.bool(n.demonitor_group(scope, x)?) } else { erl_dist.atom("no_reference") }
                _ => erl_dist.atom("unknown")
            }
        } catch { e => said(e) }
    } } } }
    if request.as_tuple(4) is .Some(r) { if r[0].is_atom("ask") { if r[1] is .Atom(name) { if r[2] is .Atom(node) {
          return try { n.call(erl_dist.named(name, node), r[3], 500)? } catch { e => said(e) }
      } } } }
      if request.as_tuple(5) is .Some(r) { if r[0].is_atom("rpc") { if r[1] is .Atom(node) { if r[2] is .Atom(module) { if r[3] is .Atom(function) { if r[4] is .List(args) {
          return try { n.rpc(node, module, function, args.clone(), 5000)? } catch { e => said(e) }
      } } } } } }
      erl_dist.atom("unknown")
  }

  // A process that ends with its first message.
  fn brief(n: erl_dist.Node) fails { erl_dist.DistError } {
      let m = n.register("brief")?
      let _ = try m.receive()
      n.unregister(move m, erl_dist.atom("bye"))
  }

  fn run(n: erl_dist.Node) needs { std.sys.Net, std.sys.Dns, std.sys.Random, std.sys.Clock, std.sys.Stdio, std.tasks.Tasks } fails { erl_dist.DistError } {
      let m = n.register("peer")?
      let tell: Vec<erl_dist.Process> = []
      scope {
          let net = fork { n.serve() }
          let short = fork { try { brief(n)? } catch { e => std.sys.Stdio.eprintln("$e") } }
          while true {
              let mail = try { m.receive()? } catch { erl_dist.Stopped { .. } => break }
              match mail {
                  .Call { from, request } => {
                      if request.is_atom("stop") {
                          n.reply(from, erl_dist.atom("ok"))
                          std.sys.Clock.sleep(std.time.millis(100))
                          n.stop()
                      } else { n.reply(from, answer(n, m, mut tell, request)) }
                  }
                  .Cast(t) => if t.as_tuple(3) is .Some(c) { if c[0].is_atom("send") { if erl_dist.Process.of(c[1]) is .Some(p) { let _ = try n.send(p, c[2]) } } }
                  .Info(t) => for p in tell { let _ = try n.send(p, erl_dist.tuple([erl_dist.atom("info"), t.clone()])) }
                  .Down { reference, reason } => for p in tell { let _ = try n.send(p, erl_dist.tuple([erl_dist.atom("down"), .Ref(reference.clone()), reason.clone()])) }
                  .Exit { reason, .. } => for p in tell { let _ = try n.send(p, erl_dist.tuple([erl_dist.atom("exit"), reason.clone()])) }
                  .Joined { reference, group, processes } => for p in tell { let _ = try n.send(p, erl_dist.tuple([.Ref(reference.clone()), erl_dist.atom("join"), group.clone(), pids(processes)])) }
                  .Left { reference, group, processes } => for p in tell { let _ = try n.send(p, erl_dist.tuple([.Ref(reference.clone()), erl_dist.atom("leave"), group.clone(), pids(processes)])) }
                  .NodeUp(name) => for p in tell { let _ = try n.send(p, erl_dist.tuple([erl_dist.atom("up"), erl_dist.atom(name)])) }
                  .NodeDown(name) => for p in tell { let _ = try n.send(p, erl_dist.tuple([erl_dist.atom("gone"), erl_dist.atom(name)])) }
              }
          }
          std.tasks.Task.join_ok(move short)
          std.tasks.Task.join_ok(move net)
      }
      n.unregister(move m, erl_dist.atom("normal"))
  }

  // What a test wants to have different, see `peer/1` there.
  fn wish(name: str) -> Option<str> needs { std.sys.Env } { std.sys.Env.var("PEER_$name") }
  fn wishes() -> erl_dist.Settings needs { std.sys.Env } {
      let s = erl_dist.Settings { name: wish("NAME") ?? "", listen: wish("LISTEN"), visible: wish("VISIBLE").is_some() }
      if wish("CONNECT") is .Some(node) { s.connect = [node.clone()] }
      if wish("GOSSIP_TO") is .Some(to) { s.gossip_to = to.clone() }
      if wish("MAX_NODES") is .Some(n) { s.max_nodes = try { std.num.parse_u64(n)? } catch { _ => 0 } }
      match wish("GOSSIP") {
          .Some("open") => s.gossip = .Open
          .Some("secret") => s.gossip = .Secret(wish("SECRET") ?? "")
          .Some("authenticated") => s.gossip = .Authenticated(wish("SECRET"))
          _ => {}
      }
      s
  }

  pub fn main() -> u8 {
      provide { std.sys.Host, std.tasks.PoolTasks } {
          let n = try { erl_dist.Node.start(wishes())? } catch { e => { std.sys.Stdio.eprintln(e.message()); return 1 } }
          std.sys.Stdio.eprintln("${n.name()} listens on port ${n.port}")
          let end: u8 = try { run(n)?; 0 } catch { e => { std.sys.Stdio.eprintln("$e"); 1 } }
          n.close()
          end
      }
  }
  """
end
