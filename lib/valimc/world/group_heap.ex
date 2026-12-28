defmodule Valimc.World.GroupHeap do
  @moduledoc """
  How much the heap of a group grows before the VM collects it.

  A group hosting players allocates tens of megabytes a tick while its live state
  stays small: a large young heap makes its collections rare, and each copies only
  what is live (VMC-081b). How much depends on its players: those far apart have a
  group each, and fifty that all took what a crowd's does held 3.7 GB. Groups
  without players keep the VM's default, so idle groups reserve nothing.

  The binaries it holds count against a limit of their own, and once those that
  survived a collection pass it, every collection is a full one, twice over: it
  copies the whole heap, and the next does so again. The VM starts from the least
  limit after each, however many it holds, so the limit follows what the group
  holds (VMC-100). What a group lets go of after it survived one waits for a full
  collection, so there is one after every twenty others.

  While threads take the turns of a wide group's mobs its process has nothing to do,
  and collects then (`collect/1`): that takes no time of the tick as long as the turns do.
  """

  # Twice as many hold on to chunks as they had been for longer.
  @full_after 20

  # So many mobs' turns take about as long as a collection.
  @worth 1000

  # As fast for one player as eight times as much.
  @each 1_000_000

  @doc """
  The least heap of a group with `players` players, at most `most` words, in steps of
  twice as many; nil without players or a `most`.
  """
  def words(0, _most), do: nil
  def words(_players, nil), do: nil
  def words(players, most), do: step(@each, players * @each, most)

  defp step(words, _wanted, most) when words >= most, do: most
  defp step(words, wanted, _most) when words >= wanted, do: words
  defp step(words, wanted, most), do: step(words * 2, wanted, most)

  @doc """
  Sets the heap of the calling process, at least `words` large (nil: the VM's
  default). `last` is what this gave last, false at first: those words and the words
  of binaries it may hold.
  """
  def follow(false, nil), do: false

  def follow(_last, nil) do
    for flag <- [:min_heap_size, :min_bin_vheap_size] do
      {^flag, default} = :erlang.system_info(flag)
      Process.flag(flag, default)
    end

    {:fullsweep_after, default} = :erlang.system_info(:fullsweep_after)
    Process.flag(:fullsweep_after, default)
    false
  end

  def follow(false, words) do
    Process.flag(:fullsweep_after, @full_after)
    Process.flag(:min_heap_size, words)
    Process.flag(:min_bin_vheap_size, words)
    {words, words}
  end

  def follow({other, limit}, words) when other != words do
    Process.flag(:min_heap_size, words)
    follow({words, limit}, words)
  end

  def follow({words, limit} = last, words) do
    # After the first collection since a full one all it counts is held.
    with {:garbage_collection, gc} <- Process.info(self(), :garbage_collection),
         1 <- gc[:minor_gcs],
         {_, info} <- Process.info(self(), :garbage_collection_info),
         wanted = max(words, 2 * info[:bin_old_vheap_size]),
         true <- wanted > limit or 2 * wanted < limit do
      Process.flag(:min_bin_vheap_size, wanted)
      {words, wanted}
    else
      _ -> last
    end
  end

  @doc "Collects while the turns of `mobs` mobs run elsewhere, unless there are too few to hide it."
  def collect(mobs) when mobs < @worth, do: :ok

  def collect(_mobs) do
    :erlang.garbage_collect(self(), type: :minor)
    :ok
  end
end
