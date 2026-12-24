defmodule Valimc.Protocol.Particles do
  @moduledoc """
  Every particle type's network id, from the command facts' particle list
  (`CommandTreeOracle`), for the simple particles effects send (VMC-037q:
  an enchantment's `spawn_particles`).
  """
  use Valimc.Data.Facts, "commands/facts.json"
  alias Valimc.Protocol.{Packets, Wire}

  @ids Map.new(@facts["particles"], &{&1["id"], &1["network_id"]})

  @doc "Every particle type's network id by name."
  def ids, do: @ids

  @doc "The network id of particle type `name` (`\"minecraft:...\"`)."
  def id(name), do: Map.fetch!(@ids, name)

  @doc """
  `ServerLevel.sendParticles` of simple particle `name` with a count of 0:
  one particle moving along `{dx, dy, dz}` at `speed`.
  """
  def moving(name, {x, y, z}, {dx, dy, dz}, speed) do
    Packets.packet("level_particles", [
      Wire.varint(Map.fetch!(@ids, name)),
      <<0, 0, x::float-64, y::float-64, z::float-64, dx::float-32, dy::float-32, dz::float-32,
        speed::float-32, speed::float-32, speed::float-32>>,
      Wire.varint(0),
      <<0>>
    ])
  end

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
