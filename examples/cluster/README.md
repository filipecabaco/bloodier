# A Blood node beside an Elixir one

`index/` is a search index written in Blood, and a node of its own. `app/` is an Elixir application that finds it
with libcluster. Both can run on one machine, or each on its own.

```sh
# in this folder
blood pkg lock
blood build index.main --release -o index.bin
RELEASE_COOKIE=secret ./index.bin
```

```sh
# in app/, in another terminal
mix deps.get
iex --name app@127.0.0.1 --cookie secret -S mix
```

```elixir
[node] = App.index_nodes()
App.add(node, 1, "the quick fox")
App.find(node, "fox")  #=> [1]
```

Stop the Blood program and start it again: libcluster brings it back. `STRATEGY` picks how `app` looks for it:
`gossip`, `auth`, `dns` or `epmd`. For the last two, `index.lan` has to be a name that resolves to the machine.
For `auth`, write `gossip: .Authenticated(.None)` in `index/src/main.blood`. The node is `index@127.0.0.1`; on a machine of
its own, set `HOST` to the address that others reach it at.

[The guide](../../guides/clusters.md) has the rest.
