defmodule Valimc.Player.Horns do
  @moduledoc """
  Blowing a goat horn (VMC-043k2, `InstrumentItem`): the others within its
  instrument's range hear it (the player's client plays its own), and every
  goat horn of the player cools down while it sounds.
  """
  alias Valimc.Player.{Cooldowns, CreativeInventory, ItemUse, Noise, Placement, Statistics, Use}
  alias Valimc.Protocol.{Instruments, ItemStack, ItemTypes, SoundEvents}
  alias Valimc.World
  alias Valimc.World.Sounds

  @item ItemTypes.id("goat_horn")

  def horn?(%ItemStack{item_id: @item}), do: true
  def horn?(_), do: false

  def use(state, hand, stack) do
    case Instruments.of(stack) do
      nil ->
        CreativeInventory.resync_inventory(state)

      instrument ->
        sound(state.player, instrument, state.connection)
        Noise.make(state.player, :instrument_play)
        state = %{state | active_use: Use.horn(stack, hand, instrument.ticks)}
        state = ItemUse.publish_item_use(state, Use.start_flags(state.player.use_flags, hand))

        state =
          if instrument.damage > 0,
            do: Placement.wear_held(state, hand, instrument.damage),
            else: state

        state =
          if instrument.ticks > 0,
            do: Cooldowns.start(state, stack, instrument.ticks),
            else: state

        Statistics.used(state, stack)
        state
    end
  end

  defp sound(%{x: x, y: y, z: z} = player, instrument, connection) do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    volume = instrument.range / 16.0
    packet = Sounds.packet_from(instrument.sound, :record, player.entity_id, seed, 1.0, volume)
    key = Valimc.Data.Grid.section(player.dimension, Valimc.Data.Grid.chunk_key(x, z))

    World.publish(
      key,
      {:sound, {x, y, z}, SoundEvents.range(instrument.sound, volume), packet, connection}
    )
  end
end
