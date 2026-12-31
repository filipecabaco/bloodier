# Clusters

A Blood program can be a node of your Elixir cluster, on a machine of its own. The two sides are equals: each
finds the other, sends messages, makes calls and hears when the other is gone. The Blood machine needs no Erlang
and no Elixir, and the Elixir side needs nothing from Bloodier.

The protocol is in `erl_dist`, a Blood package in this repository.

## A whole node

```blood
namespace words

fn count(text: str) -> erl_dist.Term {
    let seen: Map<str, i64> = Map.new()
    for w in text.split(" ") { seen.update_or_insert_str(w, { => 1 }, { mut n => n += 1 }) }
    let pairs: Vec<(erl_dist.Term, erl_dist.Term)> = []
    for w in seen.keys_view() { pairs.push((erl_dist.text(w), .Int(seen.lookup(w) ?? 0))) }
    .Map(move pairs)
}

/// The process `:words` of this node.
fn serve(node: erl_dist.Node) fails { erl_dist.DistError, erl_dist.Stopped } {
    let inbox = node.register("words")?
    defer node.unregister(move inbox, erl_dist.atom("normal"))
    while true {
        match inbox.receive()? {
            .Call { from, request } => node.reply(from, count(request.as_text() ?? ""))
            _ => {}
        }
    }
}

pub fn main() -> u8 fails { erl_dist.DistError, erl_dist.Stopped } {
    provide { std.sys.Host, std.tasks.PoolTasks } {
        let node = try {
            erl_dist.Node.start(erl_dist.Settings {
                name: "words@10.0.0.7"
                gossip: .Open
            })?
        } catch { e => {
            std.sys.Stdio.eprintln("cannot start: ${e.message()}")
            return 1
        } }
        defer node.close()
        let _ = all { serve(node)?, node.serve() }
        0
    }
}
```

Its `package.blood` names the package:

```blood
Package {
    name: "words"
    src: "src"
    deps: [Dep {
        name: "erl_dist"
        source: .Git { url: "https://github.com/filipecabaco/bloodier.git", branch: "main", path: "blood/erl_dist" }
        caps: [.Net, .Clock, .Random, .Scheduler, .Stdio, .Env, .Fs, .Process]
    }]
}
```

Build it on a machine of the kind it will run on, and copy the one file there:

```sh
blood pkg lock
blood build words.main --release -o words
RELEASE_COOKIE=.. ./words
```

On the Elixir side it is a node like any other:

```elixir
iex(app@10.0.0.2)> Node.connect(:"words@10.0.0.7")
true
iex(app@10.0.0.2)> GenServer.call({:words, :"words@10.0.0.7"}, "to be or not to be")
%{"be" => 2, "not" => 1, "or" => 1, "to" => 2}
```

[examples/cluster](https://github.com/filipecabaco/bloodier/tree/main/examples/cluster) has a larger one, with an Elixir application and libcluster.

## Finding each other

It is enough if one side finds the other. With [libcluster](https://hexdocs.pm/libcluster), Elixir does:

| Strategy | Settings of the Blood node | Tested |
|---|---|---|
| `Epmd` | `name: "words@10.0.0.7"` | yes |
| `LocalEpmd` | the same, on the same machine | yes |
| `DNSPoll` | `name: "BASENAME@IP"`, with the address that DNS has | yes |
| `Gossip` | `gossip: .Open`, or `.Secret("..")` if there is a `secret:` | yes |
| `AuthenticatedGossip` | `gossip: .Authenticated(.None)`, or `.Authenticated(.Some(".."))` if there is a `secret:` | yes |
| `Kubernetes`, `Kubernetes.DNS`, `Kubernetes.DNSSRV` | the name that the strategy makes, such as `words@` and the pod's IP | no |
| `ErlangHosts`, `Rancher` | the name that the strategy makes | no |

Those that are not tested connect by name too, so they should work.

Blood can look for nodes as well, and connects again whenever a connection is lost:

- `connect: ["app@10.0.0.2"]` stays connected to these nodes.
- `dns: ["app@app.internal"]` stays connected to `app@IP` for each address that DNS has, as `DNSPoll` does.
- `gossip:` connects to all that it hears.

## Settings

A node is set up in the program, with `erl_dist.Settings`. It reads no arguments. Only `name` is required:

| Setting | Default | |
|---|---|---|
| `name` | | `name@host`, where the host is how others reach this machine |
| `cookie` | `.None` | takes `RELEASE_COOKIE`, or else `~/.erlang.cookie` |
| `listen` | `.Some("0.0.0.0:0")` | where nodes come in. Port 0 picks one, and `.None` lets nobody in |
| `connect`, `dns` | `[]` | whom to look for, as above |
| `gossip`, `gossip_to` | `.Off`, `"233.252.1.32:45892"` | how and where to gossip |
| `visible` | `false` | be in [`Node.list()`](#being-in-the-list-of-nodes) of others |
| `epmd`, `epmd_port` | `true`, `.None` | whether to tell epmd. `.None` takes `ERL_EPMD_PORT`, or else 4369 |
| `max_nodes` | `64` | how many can be connected |

What differs from machine to machine, the program reads itself, as `config/runtime.exs` does in Elixir:

```blood
fn settings() -> erl_dist.Settings needs { std.sys.Env } {
    let ip = std.sys.Env.var("POD_IP") ?? "127.0.0.1"
    erl_dist.Settings {
        name: "words@$ip"
        listen: .Some("0.0.0.0:9100")
        gossip: .Authenticated(std.sys.Env.var("GOSSIP_SECRET"))
    }
}
```

Keep the cookie and secrets out of the code.

## What a node can do

| | In Blood | On the Elixir side |
|---|---|---|
| Answer calls | `.Call { from, request } => node.reply(from, answer)` | `GenServer.call({:words, node}, request)` |
| Take casts and messages | `.Cast(term)`, `.Info(term)` | `GenServer.cast/2`, `send/2` |
| Send | `node.send(erl_dist.named("Elixir.App.Events", other), term)?` | `handle_info/2` |
| Call | `node.call(process, request, 5000)?` | `handle_call/3` |
| Run a function | `node.rpc(other, "Elixir.String", "upcase", [erl_dist.text("a")], 5000)?` | nothing |
| Watch a process | `node.monitor(inbox, process)?`, then `.Down` | `Process.monitor({:words, node})` |
| Watch nodes | `node.watch_nodes(inbox)`, then `.NodeUp` and `.NodeDown` | `:net_kernel.monitor_nodes(true, node_type: :all)` |
| Join a `:pg` group | `node.join("pg", erl_dist.atom("words"), inbox)?` | `:pg.get_members(:words)` |

`node.mailbox()` makes a process without a name. Its `pid()` works in Elixir as any other. A program can have many
processes: open each mailbox in the task that reads it.

## Process groups

A Blood node can take part in `:pg`, with OTP 26 or newer on the other side. Then Elixir needs to know neither its
name nor that of its process, and several Blood nodes can share the work:

```blood
/// Answers calls to the group `:words`.
fn serve(node: erl_dist.Node) fails { erl_dist.DistError, erl_dist.Stopped } {
    node.start_scope("pg")?
    let inbox = node.mailbox()
    defer node.unregister(move inbox, erl_dist.atom("normal"))
    node.join("pg", erl_dist.atom("words"), inbox)?
    while true {
        match inbox.receive()? {
            .Call { from, request } => node.reply(from, request)
            _ => {}
        }
    }
}
```

```elixir
# With `%{id: :pg, start: {:pg, :start_link, []}}` in your supervisor
:words |> :pg.get_members() |> Enum.random() |> GenServer.call("hello")
```

Blood has all that `:pg` has, with the scope as the first argument, or after the mailbox:

| `:pg` | Blood |
|---|---|
| `start_link/1` | `node.start_scope(scope)?` |
| `join/3`, `leave/3` | `node.join(scope, group, inbox)?`, `node.leave(scope, group, inbox)?`, for one process at a time |
| `get_members/2`, `get_local_members/2` | `node.members(scope, group)?`, `node.local_members(scope, group)?` |
| `which_groups/1`, `which_local_groups/1` | `node.groups(scope)?`, `node.local_groups(scope)?` |
| `monitor/2`, `monitor_scope/1` | `node.monitor_group(inbox, scope, group)?`, `node.monitor_scope(inbox, scope)?`, then `.Joined` and `.Left` |
| `demonitor/2` | `node.demonitor_group(scope, reference)?` |

A process also leaves when its mailbox is closed or its node goes. The name of the scope has to be the
same on both sides: `pg` is the default one, and `:pg.start_link(:mine)` starts another. A scope that starts after the
nodes have connected is found within a few seconds.

## Being in the list of nodes

A Blood node is hidden, as Erlang's own nodes in C are: `Node.list(:hidden)` and `Node.list(:connected)` have it, and
`Node.list()` does not. Set `visible: true` to have it there too. Before you do, check what your code and
libraries do with that list:

- It cannot run Elixir. `:rpc` and `:erpc` calls to it give `:notsup` at once, so `:erpc.multicall(Node.list(), ..)`
  has an error among its results. `GenServer.multi_call/4` lists it as a node that did not answer.
- Names and locks of `:global` go on without it. But `:global.sync/0` waits as long as a visible Blood node is
  connected, as it does for an Erlang node with `-connect_all false`.
- Other nodes are not told about it, so each still needs a connection of its own.

## Good to know

- **Each Elixir node needs a connection of its own.** libcluster on every one of them sees to that.
- **It takes no part in `:global` or Phoenix's PubSub.**
- **It runs no Elixir code.** `Node.spawn/2` and `:rpc.call/4` to it do not work.
- **A trap ends the whole program**, as an unhandled crash ends a VM. Calls that wait exit with `:noconnection`, and
  monitors fire. Let systemd, Docker or Kubernetes start it again: it comes back under its name.
- **Mailboxes have no limit**, as in Erlang. Use calls where the sender should wait.
- **Ports.** Other machines have to reach the port of `listen`, which is a random one by default, and 4369 for
  `epmd`. For a firewall use `listen: .Some("0.0.0.0:9100")`. Gossip needs UDP port 45892.
- **`epmd`.** Where none runs, the node answers in its place, also for other nodes on that machine. Unlike the real
  one, it lets other machines register names.
- **One gossip listener for each machine.** A second program on the same machine cannot have the port. It says so,
  still sends its name, and is found by those who hear it.
- It needs OTP 26 or newer on the other side.

## Safety

- Whoever has the cookie controls every Erlang node of the cluster. Run a node only on machines you trust as much as
  your own. The cookie comes from `RELEASE_COOKIE` or `~/.erlang.cookie`, unless the program sets it.
- Nothing on the way is encrypted. Between machines, use a private network or a tunnel such as WireGuard.
- `caps:` in `package.blood` says what `erl_dist` may touch. It gets nothing that is not listed there.
