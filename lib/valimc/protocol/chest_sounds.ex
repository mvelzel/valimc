defmodule Valimc.Protocol.ChestSounds do
  @moduledoc "The sounds of opened and closed chests, barrels, shulker boxes and ender chests, with their float32 pitch."
  alias Valimc.Data.{BuiltinRegistries, Float32}
  alias Valimc.Protocol.{Packets, Wire}
  # `SoundSource.BLOCKS`.
  @source 4
  sound = fn name -> BuiltinRegistries.id("minecraft:sound_event", "minecraft:block." <> name) end
  opened = fn name -> {sound.(name <> ".open"), sound.(name <> ".close")} end
  @chest opened.("chest")
  @barrel opened.("barrel")
  @shulker opened.("shulker_box")
  @ender opened.("ender_chest")
  # `CopperChestBlock.getHingeSound`: exposed copper sounds as unaffected.
  @copper {opened.("copper_chest"), opened.("copper_chest"), opened.("copper_chest_weathered"),
           opened.("copper_chest_oxidized")}

  def pitch(draw) when is_number(draw) and draw >= 0 and draw < 1,
    do:
      {:ok,
       Float32.round(Float32.round(0.9) + Float32.round(Float32.round(draw) * Float32.round(0.1)))}

  def pitch(_), do: {:error, :invalid_chest_sound}

  @doc """
  A chest's (or, with `{:copper_chest, stage}`, a copper chest's at its
  weathering stage 0..3, VMC-032c4; with `:shulker_box`, a shulker box's,
  `ShulkerBoxBlockEntity.startOpen/stopOpen`, and with `:ender_chest` an ender
  chest's, `EnderChestBlockEntity`'s `onOpen`/`onClose`) open or close sound
  at the centre of cell `{x, y, z}`: volume 0.5, pitch `0.9 + draw * 0.1`.
  """
  def packet(open?, position, draw, seed, kind \\ :chest)

  def packet(open?, {x, y, z}, draw, seed, kind)
      when (kind in [:chest, :shulker_box, :ender_chest] or
              (is_tuple(kind) and elem(kind, 0) == :copper_chest and elem(kind, 1) in 0..3)) and
             is_boolean(open?) and is_number(x) and
             is_integer(y) and
             is_number(z) and
             abs(x) <= 29_999_984 and abs(z) <= 29_999_984 and y in -64..319 and
             is_integer(seed) and seed >= -9_223_372_036_854_775_808 and
             seed <= 9_223_372_036_854_775_807 do
    with {:ok, pitch} <- pitch(draw) do
      {:ok,
       Packets.packet("sound", [
         Wire.varint(sound(kind, open?) + 1),
         Wire.varint(@source),
         <<trunc(8 * x + 4)::signed-32, 8 * y + 4::signed-32, trunc(8 * z + 4)::signed-32,
           0.5::float-32, pitch::float-32, seed::signed-64>>
       ])}
    end
  end

  def packet(_, _, _, _, _), do: {:error, :invalid_chest_sound}

  defp sound(kind, open?), do: elem(sounds(kind), if(open?, do: 0, else: 1))

  defp sounds(:chest), do: @chest
  defp sounds(:shulker_box), do: @shulker
  defp sounds(:ender_chest), do: @ender
  defp sounds({:copper_chest, stage}), do: elem(@copper, stage)

  @doc """
  A barrel's open or close sound at `at`, the centre of its front face
  (`BarrelBlockEntity.playSound`: volume 0.5, the chest's pitch draw).
  """
  def barrel_packet(open?, {x, y, z}, draw, seed)
      when is_boolean(open?) and is_number(x) and is_number(y) and is_number(z) and
             abs(x) <= 29_999_985 and abs(z) <= 29_999_985 and y >= -64 and y <= 320 and
             is_integer(seed) and seed >= -9_223_372_036_854_775_808 and
             seed <= 9_223_372_036_854_775_807 do
    with {:ok, pitch} <- pitch(draw) do
      {:ok,
       Packets.packet("sound", [
         Wire.varint(elem(@barrel, if(open?, do: 0, else: 1)) + 1),
         Wire.varint(@source),
         <<trunc(8 * x)::signed-32, trunc(8 * y)::signed-32, trunc(8 * z)::signed-32,
           0.5::float-32, pitch::float-32, seed::signed-64>>
       ])}
    end
  end

  def barrel_packet(_, _, _, _), do: {:error, :invalid_chest_sound}

  @doc "Native stock sound range16, measured from the block center to the player's feet."
  def audible?(%{x: px, y: py, z: pz}, {x, y, z}) do
    dx = x + 0.5 - px
    dy = y + 0.5 - py
    dz = z + 0.5 - pz
    dx * dx + dy * dy + dz * dz < 256.0
  end
end
