defmodule Valimc.Protocol.Particles do
  @moduledoc """
  Every particle type's network id, from the command facts' particle list
  (`CommandTreeOracle`), and the packets of the particles that the server sends.
  """
  use Valimc.Data.Facts, "commands/facts.json"
  alias Valimc.Data.Blocks
  alias Valimc.Protocol.{ItemTypes, Packets, Wire}

  @ids Map.new(@facts["particles"], &{&1["id"], &1["network_id"]})

  @doc "Every particle type's network id by name."
  def ids, do: @ids

  @doc "The network id of particle type `name` (`\"minecraft:...\"`)."
  def id(name), do: Map.fetch!(@ids, name)

  @doc """
  The particle that `form` is in a file of a pack: `{id, option}` for `packet/7`. An item's
  components are left out.
  """
  def encoded(%{"type" => "minecraft:" <> kind = type} = form), do: {id(type), option(kind, form)}

  defp option(kind, %{"block_state" => state})
       when kind in ~w(block block_marker falling_dust dust_pillar block_crumble),
       do: Wire.varint(block_state(state))

  defp option("dust", form), do: <<form["color"]::32, form["scale"]::float-32>>

  defp option("dust_color_transition", form),
    do: <<form["from_color"]::32, form["to_color"]::32, form["scale"]::float-32>>

  defp option(kind, form) when kind in ~w(effect instant_effect),
    do: <<form["color"] || -1::32, form["power"] || 1.0::float-32>>

  defp option("dragon_breath", form), do: <<form["power"] || 1.0::float-32>>

  defp option(kind, form) when kind in ~w(entity_effect tinted_leaves flash),
    do: <<form["color"]::32>>

  defp option("bubble_column_up", form), do: <<form["pop_chance"] || 0.0::float-32>>
  defp option("current_down", form), do: <<form["radius"]::float-32>>
  defp option("sculk_charge", form), do: <<form["roll"]::float-32>>
  defp option("shriek", form), do: Wire.varint(form["delay"])
  defp option(kind, form) when kind in ~w(geyser geyser_plume), do: <<form["water_blocks"]::32>>

  defp option(kind, form) when kind in ~w(geyser_base geyser_poof),
    do: <<form["water_blocks"]::32, form["burst_impulse_base"]::float-32>>

  defp option("trail", %{"target" => [x, y, z]} = form) do
    [
      <<x::float-64, y::float-64, z::float-64, form["color"]::32>>,
      Wire.varint(form["duration"])
    ]
  end

  # Only a block's place can be written in a file (`PositionSourceType`'s first).
  defp option("vibration", %{"destination" => %{"pos" => [x, y, z]}} = form),
    do: [Wire.varint(0), Wire.position({x, y, z}), Wire.varint(form["arrival_in_ticks"])]

  defp option("item", %{"item" => item}) do
    {name, count} = if is_map(item), do: {item["id"], item["count"] || 1}, else: {item, 1}
    [Wire.varint(ItemTypes.id(name)), Wire.varint(count), <<0, 0>>]
  end

  defp option(_plain, _form), do: []

  defp block_state(%{"id" => "minecraft:" <> name} = state),
    do: Blocks.state(name, state["properties"] || %{})

  defp block_state("minecraft:" <> name), do: Blocks.default_state(name)

  @doc """
  One `minecraft:trail` particle (`TrailParticleOption`, VMC-031d) that flies
  from `at` to `target` in `ticks`, in the RGB `color`; `always`: whatever
  the client's particle settings.
  """
  def trail(at, {tx, ty, tz}, color, ticks, always \\ false) do
    option = [<<tx::float-64, ty::float-64, tz::float-64, color::32>>, Wire.varint(ticks)]
    spread("minecraft:trail", option, at, {0.0, 0.0, 0.0}, 0.0, 1, always)
  end

  @doc """
  `ServerLevel.sendParticles` of simple particle `name` with `count`
  particles spread by `{dx, dy, dz}` at `speed` (VMC-032c6a: a decorated
  pot's dust plumes).
  """
  def spread(name, at, spread, speed, count), do: spread(name, [], at, spread, speed, count)

  @doc """
  What rises from the open top `{x, y, z}` of a bubble column with something
  in it (`Entity.sendBubbleColumnParticles`): two splashes and two bubbles,
  `{name, position, spread, speed}` each, where `random` (`fn -> 0.0..1.0`)
  puts them.
  """
  def bubbles({x, y, z}, random \\ &:rand.uniform/0) do
    for _ <- 1..2,
        {name, spread, speed} <- [
          {"minecraft:splash", {0.0, 0.0, 0.0}, 1.0},
          {"minecraft:bubble", {0.0, 0.01, 0.0}, 0.2}
        ],
        do: {name, {x + random.(), y + 1.0, z + random.()}, spread, speed}
  end

  @doc "`spread/5` of particle `name` of block state `block` (`BlockParticleOption`)."
  def block(name, block, at, spread, speed, count),
    do: spread(name, Wire.varint(block), at, spread, speed, count)

  @doc """
  `spread/5` of particle `name` with its encoded `option` (`ParticleOptions`);
  `always`: whatever the client's settings and from afar.
  """
  def spread(name, option, {x, y, z}, {dx, dy, dz}, speed, count, always \\ false) do
    particle = {Map.fetch!(@ids, name), option}
    packet(particle, {x, y, z}, {dx, dy, dz}, {speed, speed, speed}, count, 0, always)
  end

  @doc """
  `ServerLevel.sendParticles` of particle `{id, option}` with a speed each
  way; `mode` its `RandomizationType` (0: its default, 1: `ALTERNATIVE`, 2:
  `ALTERNATIVE_WITH_SPEED`).
  """
  def packet(particle, at, spread, speeds, count, mode, always \\ false) do
    {{id, option}, {x, y, z}, {dx, dy, dz}, {sx, sy, sz}} = {particle, at, spread, speeds}
    always = if always, do: 1, else: 0

    Packets.packet("level_particles", [
      Wire.varint(id),
      option,
      <<always, always, x::float-64, y::float-64, z::float-64, dx::float-32, dy::float-32,
        dz::float-32, sx::float-32, sy::float-32, sz::float-32>>,
      Wire.varint(count),
      Wire.varint(mode)
    ])
  end
end
