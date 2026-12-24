defmodule Valimc.Protocol.Cues do
  @moduledoc """
  What a section's mobs were heard and seen doing in a tick (VMC-042d):
  steps, landings and particles, packed natively (`mobs::cue`) as `<<x, y,
  z, reach::float-64, kind, size::16, payload::binary-size(size)>>` each,
  for the sessions near to pick theirs from.
  """
  alias Valimc.Data.Grid
  alias Valimc.Protocol.Packets

  @doc "The packets of `cues` a player at `at` with `chunks` loaded gets."
  def near(cues, {px, py, pz}, chunks) do
    for <<x::float-64, y::float-64, z::float-64, reach::float-64, kind, size::16,
          payload::binary-size(size) <- cues>>,
        (x - px) * (x - px) + (y - py) * (y - py) + (z - pz) * (z - pz) < reach * reach,
        MapSet.member?(chunks, Grid.chunk_key(floor(x), floor(z))),
        do: Packets.packet(if(kind == 0, do: "sound", else: "level_particles"), payload)
  end
end
