# Samples :erlang.memory/0 of a running node until a stop file appears.
# Used by scripts/mem-probe.sh. Output: one line per sample,
#   <ms since start> <total> <processes> <binary> <ets> <code>   (bytes)
#
# Usage: elixir --sname <name> scripts/mem_sampler.exs <target-node> <out-file> <stop-file>

[target, out_file, stop_file] = System.argv()
target = String.to_atom(target)

if Node.connect(target) != true do
  IO.puts(:stderr, "cannot connect to #{target}")
  System.halt(2)
end

start = System.monotonic_time(:millisecond)
{:ok, io} = File.open(out_file, [:write, :utf8])

sample = fn ->
  case :rpc.call(target, :erlang, :memory, []) do
    mem when is_list(mem) ->
      t = System.monotonic_time(:millisecond) - start

      IO.puts(
        io,
        "#{t} #{mem[:total]} #{mem[:processes]} #{mem[:binary]} #{mem[:ets]} #{mem[:code]}"
      )

    _ ->
      :ok
  end
end

loop = fn loop ->
  sample.()

  if File.exists?(stop_file) do
    File.close(io)
  else
    Process.sleep(50)
    loop.(loop)
  end
end

loop.(loop)
