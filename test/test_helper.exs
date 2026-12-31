# The nodes of `cluster_test.exs` have to find this VM.
System.cmd("epmd", ["-daemon"])
{:ok, _} = Node.start(:"bloodier-#{System.pid()}@127.0.0.1", :longnames)

# Lost processes are logged, and many tests lose some on purpose.
ExUnit.start(capture_log: true)
