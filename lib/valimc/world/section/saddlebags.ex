defmodule Valimc.World.Section.Saddlebags do
  @moduledoc """
  What a horse or llama of the section wears and carries, as its menu shows it
  (`AbstractHorse.openCustomInventoryScreen`, VMC-046c3): a slot for its
  saddle, one for its armour or carpet, then its chest's. They are the
  mob's own (`Valimc.Native.mob_section_mount/2`), so they move, save and
  hand off with it; `Valimc.World.Section.Cargo` answers the player's menu
  (`Valimc.Player.Cargo`) through `act/4` for a mob as for a chest boat.
  """
  import Valimc.World.Section
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Native

  @doc """
  `Section.Cargo.handle/3` for the mob `entry`. `{:open, grant}` is `:gone`
  unless it is tame and the `player` of the grant is on it or nobody is; a
  view's `mount` says what its two first slots take
  (`Valimc.Menus.Menu.mount/1`).
  """
  def act(state, id, entry, {:open, %{player: player}}) do
    {riders, _} = Body.riding(entry.body)
    mine = List.keymember?(entry.body.players, player, 0)

    case look(state, id, entry) do
      {:ok, view} when riders == [] or mine -> {{:ok, view}, state}
      _ -> {:gone, state}
    end
  end

  def act(state, id, entry, :view) do
    case look(state, id, entry) do
      {:ok, view} -> {{:ok, view}, state}
      :gone -> {:gone, state}
    end
  end

  def act(state, id, entry, {:put, slots}) do
    with {:ok, %{slots: before}} when tuple_size(before) == tuple_size(slots) <-
           look(state, id, entry),
         {:ok, state} <- load(state, id, changes(before, slots)) do
      {:ok, state}
    else
      _ -> {:refused, state}
    end
  end

  @doc "The menu's slots of mob `id`, tame or not: `{:ok, stacks}` or `:none`."
  def slots(state, id) do
    with {:ok, {_, _, _, stacks}} <- Native.mob_section_mount(ref(state), id),
         do: {:ok, List.to_tuple(stacks)}
  end

  @doc "Whether mob `id` is alive, tame and without a chest."
  def bare?(state, id),
    do: match?({:ok, {true, _, 0, _}}, Native.mob_section_mount(ref(state), id))

  @doc """
  Mob `id` holds other stacks in slots of its menu (`{slot, stack | nil}`), or
  gets or loses its chest (`{-1, on}`): `{:ok, state}`, or `:refused`.
  """
  def load(state, _id, []), do: {:ok, state}

  def load(state, id, changes) do
    case Native.mob_section_load(ref(state), id, changes) do
      {:ok, {true, events, {position, row}}} ->
        store = Store.native_change(state.entities.store, id, position, row, events)
        {:ok, put_entities(state, store)}

      _ ->
        :refused
    end
  end

  defp look(state, id, %{body: body} = entry) do
    with {:ok, {true, saddled, columns, stacks}} <- Native.mob_section_mount(ref(state), id) do
      {:ok,
       %{
         id: id,
         box: box(entry),
         slots: List.to_tuple(stacks),
         mount: %{type: body.type, saddled: saddled, columns: columns}
       }}
    else
      # Wild, dying or no horse.
      _ -> :gone
    end
  end

  defp box(%{entity: %{x: x, y: y, z: z}, body: %{dimensions: {width, height, _}}}) do
    half = width / 2
    {x - half, y * 1.0, z - half, x + half, y + height, z + half}
  end

  defp changes(before, slots) do
    for {{old, new}, slot} when old != new <-
          Tuple.to_list(before) |> Enum.zip(Tuple.to_list(slots)) |> Enum.with_index(),
        do: {slot, new}
  end

  defp ref(state), do: state.entities.store.native.ref
end
