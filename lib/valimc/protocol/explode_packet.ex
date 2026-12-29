defmodule Valimc.Protocol.ExplodePacket do
  @moduledoc """
  Vanilla's `ClientboundExplodePacket` (VMC-050a): the centre, radius, the
  count of cells the rays reached, then the default explosion's particle
  (small below radius 2 or without block changes, else the emitter),
  `GENERIC_EXPLODE` and the default block particles, which `ExplosionOracle
  packet` encodes once. An explosion may have no particle or no sound. What it
  pushes is told apart (`EntityPackets.add_motion/2`).
  """
  use Valimc.Data.Facts, "protocol/explosion_packet.json"
  alias Valimc.Data.BuiltinRegistries
  alias Valimc.Protocol.{Data, Particles, SoundEvents, Wire}

  # Each as clients hear it and as they do a silent source's, without a sound.
  shown = fn name, sound ->
    whole = Base.decode16!(@facts[name], case: :lower)
    holder = <<1>> <> Wire.varint(BuiltinRegistries.id("minecraft:sound_event", sound) + 1)
    {whole, :binary.replace(whole, holder, <<0>>)}
  end

  @small shown.("small", "minecraft:entity.generic.explode")
  @large shown.("large", "minecraft:entity.generic.explode")
  # A wind burst's gusts and the breeze's burst, without block particles.
  @wind_small shown.("wind_small", "minecraft:entity.breeze.wind_burst")
  @wind_large shown.("wind_large", "minecraft:entity.breeze.wind_burst")
  # Wind Burst's gusts with the wind charge's burst (VMC-037q).
  @wind_charge_small shown.("wind_charge_small", "minecraft:entity.wind_charge.wind_burst")
  @wind_charge_large shown.("wind_charge_large", "minecraft:entity.wind_charge.wind_burst")
  for {whole, quiet} <- [
        @small,
        @large,
        @wind_small,
        @wind_large,
        @wind_charge_small,
        @wind_charge_large
      ],
      byte_size(quiet) >= byte_size(whole),
      do: raise("An explosion's sound differs from the oracle's")

  unless Data.id(:play, :clientbound, "explode") == @facts["id"],
    do: raise("Explode packet id differs from the oracle's")

  @doc """
  What clients show and play of an enchantment's explosion (`ExplodeEffect` in the form of
  its file), as a small one and a large one.
  """
  def shown(form) do
    blocks =
      for burst <- form["block_particles"] || [] do
        [
          particle(burst["particle"]),
          <<burst["scaling"] || 1.0::float-32, burst["speed"] || 1.0::float-32>>,
          Wire.varint(burst["weight"])
        ]
      end

    rest = [Wire.varint(length(blocks)) | blocks]

    show = fn size ->
      seen = optional(form[size], &particle/1)
      heard = optional(form["sound"], &SoundEvents.holder/1)
      {IO.iodata_to_binary([seen, heard | rest]), IO.iodata_to_binary([seen, <<0>> | rest])}
    end

    {show.("small_particle"), show.("large_particle")}
  end

  defp optional(nil, _), do: <<0>>
  defp optional(value, write), do: [<<1>>, write.(value)]

  defp particle(form) do
    {id, option} = Particles.encoded(form)
    [Wire.varint(id), option]
  end

  @doc """
  The packet for an explosion at `{x, y, z}` of `radius` whose rays reached
  `count` cells; `small` picks the small particle and `wind` a wind burst's: `true` with the breeze's burst,
  `:wind_charge` with the wind charge's, or as `shown/1` has it. A `silent` one is not
  heard.
  """
  def packet({x, y, z}, radius, count, small, wind \\ false, silent \\ false) do
    {heard, quiet} =
      case {wind, small} do
        {false, true} -> @small
        {false, false} -> @large
        {true, true} -> @wind_small
        {true, false} -> @wind_large
        {:wind_charge, true} -> @wind_charge_small
        {:wind_charge, false} -> @wind_charge_large
        {{small, _}, true} -> small
        {{_, large}, false} -> large
      end

    {Data.id(:play, :clientbound, "explode"),
     [
       <<x * 1.0::float-64, y * 1.0::float-64, z * 1.0::float-64, radius * 1.0::float-32,
         count::signed-32>>,
       if(silent, do: quiet, else: heard)
     ]}
  end
end
