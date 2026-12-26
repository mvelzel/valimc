defmodule Valimc.World.TagSwap do
  @moduledoc """
  Puts other tags in force while people play (VMC-008b1).

  `prepare/1` works out everything the server makes of the tags beside the
  running game: the values of `Valimc.Data.Tags.tagged/2`, what clients are
  sent, the facts in Rust and the block rules. `commit/2` then holds every group
  between two of its messages, swaps it all and lets them go. A group's tick is
  one message, so it sees the tags of before or those of after, never both; the
  first tick after the commit is the first of the new tags.

  A hold lasts as long as the swap of a few terms and pointers. A group is held
  by a process of its own, which lets it go when the swap is done or its owner
  dies. A group waiting for another that is held cannot be: after `@patience` all
  go on and it is tried again; at last the swap is done without the hold, and the
  log says so.
  """

  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt

  require Logger
  alias Valimc.Data.{BlockFacts, Tags}
  alias Valimc.Entity.MobFacts
  alias Valimc.Menus.Recipes
  alias Valimc.Native
  alias Valimc.Protocol.Data
  alias Valimc.World.{BlockRules, Spawning}

  @patience 1_000
  @tries 5
  @retire_ms 61_000

  @doc """
  What `commit/2` swaps in for `tags` and the `recipes` that come with them, or
  nil when nothing of it changes: the recipes say what lambs dyed sheep have.
  """
  def prepare(tags, recipes \\ Recipes.table()) do
    mixes = MobFacts.sheep_mixes(recipes)

    if tags != Tags.in_force() or mixes != MobFacts.sheep_mixes() do
      # Every name vanilla has: a rule asks for an empty tag, not for a missing one.
      facts = Tags.complete(tags)
      BlockFacts.install!(facts)
      Spawning.install!(facts)
      MobFacts.install!(facts, mixes)

      %{
        values: Tags.prepare(tags),
        payload: Data.update_tags(tags),
        rules: BlockRules.build(facts)
      }
    end
  end

  @doc """
  Swaps `prepared` in, and runs `also` in the same hold: what else has to change
  in that step. Without `prepared` there is no hold.
  """
  def commit(nil, also), do: also.()

  def commit(prepared, also) do
    held(@tries, fn ->
      Tags.publish(prepared.values)
      Data.publish_tags(prepared.payload)
      BlockRules.publish(prepared.rules)
      Native.facts_commit()
      also.()
    end)
  end

  @doc "Frees the facts a commit replaced, once no call can still read them."
  def retire_later(server), do: Process.send_after(server, :retire_facts, @retire_ms)

  def retire, do: Native.facts_retire()

  defp held(0, swap) do
    Logger.warning("The tags changed while groups ticked: they could not all be held")
    swap.()
  end

  defp held(tries, swap) do
    ref = make_ref()

    case hold(ref, %{}, System.monotonic_time(:millisecond) + @patience) do
      {:ok, holders} ->
        try do
          swap.()
        after
          release(ref, holders)
        end

      {:late, holders} ->
        release(ref, holders)
        Process.sleep(50)
        held(tries - 1, swap)
    end
  end

  # Holds the groups there are, and looks again: one may have been made meanwhile.
  defp hold(ref, holders, deadline) do
    case groups() -- Map.keys(holders) do
      [] ->
        {:ok, holders}

      groups ->
        owner = self()
        new = Map.new(groups, &{&1, spawn(fn -> holder(&1, owner, ref) end)})
        holders = Map.merge(holders, new)

        if Enum.all?(new, fn {_, holder} -> held?(ref, holder, deadline) end),
          do: hold(ref, holders, deadline),
          else: {:late, holders}
    end
  end

  defp held?(ref, holder, deadline) do
    receive do
      {^ref, ^holder, :held} -> true
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> false
    end
  end

  defp release(ref, holders) do
    for {_, holder} <- holders, do: send(holder, {ref, :release})
    flush(ref)
  end

  defp flush(ref) do
    receive do
      {^ref, _, :held} -> flush(ref)
    after
      0 -> :ok
    end
  end

  # One that is held after its release was asked for is let go at once.
  defp holder(group, owner, ref) do
    monitor = Process.monitor(owner)
    alive? = system(fn -> :sys.suspend(group, :infinity) end)
    send(owner, {ref, self(), :held})

    receive do
      {^ref, :release} -> :ok
      {:DOWN, ^monitor, :process, _, _} -> :ok
    end

    if alive?, do: system(fn -> :sys.resume(group, :infinity) end)
  end

  # A group that ends is no longer in the way.
  defp system(call) do
    call.() == :ok
  catch
    :exit, _ -> false
  end

  # By the Directory: the registry has nobody for a section on its way.
  defp groups, do: Valimc.World.Directory.groups()
end
