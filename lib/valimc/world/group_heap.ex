defmodule Valimc.World.GroupHeap do
  @moduledoc """
  How much the heap of a group grows before the VM collects it.

  A group hosting players allocates tens of megabytes a tick while its live state
  stays small: a large young heap makes its collections rare, and each copies only
  what is live (VMC-081b). Groups without players keep the VM's default, so idle
  groups reserve nothing.

  The binaries it holds count against a limit of their own, and once those that
  survived a collection pass it, every collection is a full one, twice over: it
  copies the whole heap, and the next does so again. The VM starts from the least
  limit after each, however many it holds, so the limit follows what the group
  holds (VMC-100). What a group lets go of after it survived one waits for a full
  collection, so there is one after every ten others.
  """

  # With 40 a group of 50 players kept 600 MB more, most of it chunks as they had been.
  @full_after 10

  @doc """
  Sets the heap of the calling process, at least `words` large (nil: the VM's
  default). `limit` is what this gave last, false at first: the words of binaries
  it may hold.
  """
  def follow(false, nil), do: false

  def follow(_limit, nil) do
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
    words
  end

  def follow(limit, words) do
    # After the first collection since a full one all it counts is held.
    with {:garbage_collection, gc} <- Process.info(self(), :garbage_collection),
         1 <- gc[:minor_gcs],
         {_, info} <- Process.info(self(), :garbage_collection_info),
         wanted = max(words, 2 * info[:bin_old_vheap_size]),
         true <- wanted > limit or 2 * wanted < limit do
      Process.flag(:min_bin_vheap_size, wanted)
      wanted
    else
      _ -> limit
    end
  end
end
