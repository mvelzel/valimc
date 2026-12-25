defmodule Valimc.Protocol.ExplodePacket do
  @moduledoc """
  Vanilla's `ClientboundExplodePacket` (VMC-050a): the centre, radius, the
  count of cells the rays reached, the knockback of the player it is sent
  to (or none), then the default explosion's particle (small below radius 2
  or without block changes, else the emitter), `GENERIC_EXPLODE` and the
  default block particles, which `ExplosionOracle packet` encodes once, and
  whether the sound plays. The client plays the effects and adds the
  knockback to its own motion.
  """
  use Valimc.Data.Facts, "protocol/explosion_packet.json"
  alias Valimc.Protocol.{Data, Particles, SoundEvents, Wire}

  @small Base.decode16!(@facts["small"], case: :lower)
  @large Base.decode16!(@facts["large"], case: :lower)
  # A wind burst's gusts and the breeze's burst, without block particles.
  @wind_small Base.decode16!(@facts["wind_small"], case: :lower)
  @wind_large Base.decode16!(@facts["wind_large"], case: :lower)
  # Wind Burst's gusts with the wind charge's burst (VMC-037q).
  @wind_charge_small Base.decode16!(@facts["wind_charge_small"], case: :lower)
  @wind_charge_large Base.decode16!(@facts["wind_charge_large"], case: :lower)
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

    rest = [SoundEvents.holder(form["sound"]), Wire.varint(length(blocks)) | blocks]
    show = &IO.iodata_to_binary([particle(form[&1]) | rest])
    {show.("small_particle"), show.("large_particle")}
  end

  defp particle(form) do
    {id, option} = Particles.encoded(form)
    [Wire.varint(id), option]
  end

  @doc """
  The packet for an explosion at `{x, y, z}` of `radius` whose rays reached
  `count` cells; `knockback` is `{x, y, z}` or nil, `small` picks the small
  particle and `wind` a wind burst's: `true` with the breeze's burst,
  `:wind_charge` with the wind charge's, or as `shown/1` has it.
  """
  def packet({x, y, z}, radius, count, knockback, small, wind \\ false) do
    knockback =
      case knockback do
        nil -> <<0>>
        {kx, ky, kz} -> <<1, kx * 1.0::float-64, ky * 1.0::float-64, kz * 1.0::float-64>>
      end

    {Data.id(:play, :clientbound, "explode"),
     [
       <<x * 1.0::float-64, y * 1.0::float-64, z * 1.0::float-64, radius * 1.0::float-32,
         count::signed-32>>,
       knockback,
       case {wind, small} do
         {false, true} -> @small
         {false, false} -> @large
         {true, true} -> @wind_small
         {true, false} -> @wind_large
         {:wind_charge, true} -> @wind_charge_small
         {:wind_charge, false} -> @wind_charge_large
         {{small, _}, true} -> small
         {{_, large}, false} -> large
       end,
       <<1>>
     ]}
  end
end
