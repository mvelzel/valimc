defmodule Valimc.World.Maps.Banners do
  @moduledoc """
  The banners in the world as a map marks them (`MapBanner.fromWorld`,
  VMC-051d3): the colour is the block's, the name its block entity's.
  """
  alias Valimc.Data.{Blocks, Grid, NBT}
  alias Valimc.Text
  alias Valimc.World
  alias Valimc.World.Region

  @colours for id <- 0..(Blocks.block_count() - 1),
               name = Blocks.name(id),
               Blocks.class(Blocks.default_state(name)) in ["BannerBlock", "WallBannerBlock"],
               into: %{},
               do: {id, String.replace(name, ~r/(_wall)?_banner$/, "")}

  @doc "The colour of the banner that block `state` is, or nil."
  def colour(nil), do: nil
  def colour(state), do: @colours[Blocks.block_id(state)]

  @doc "The name in a banner's block entity (`Region.block_entity/2`), or nil."
  def name(%{nbt: nbt}) do
    with {:ok, {:compound, %{"CustomName" => tag}}} <- NBT.read(nbt),
         {:ok, text} <- Text.Codec.canonical(tag),
         do: text,
         else: (_ -> nil)
  end

  def name(_), do: nil

  @doc "The names of the banners at `positions` that can be read now: `[{position, name}]`."
  def names(dimension, positions) do
    for {x, _, z} = position <- positions,
        key = Grid.section(dimension, Grid.chunk_key(x, z)),
        {:ok, owner} <- [World.existing_owner(key)],
        {:ok, entry} <- [Region.block_entity(owner, position)],
        do: {position, name(entry)}
  end
end
