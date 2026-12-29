defmodule Valimc.AnvilChunkTest do
  @moduledoc "Chunk NBT to section storage (VMC-021b); the `chunk_sections` oracle checks vanilla worlds."
  use ExUnit.Case, async: true
  import Bitwise
  alias Valimc.Native
  alias Valimc.Storage.Anvil.Chunk
  alias Valimc.Storage.Schema
  alias Valimc.Protocol.Data
  alias Valimc.Data.Blocks
  alias Valimc.World.Blocks, as: Storage

  @plains Data.registry_id("minecraft:worldgen/biome", "minecraft:plains")
  @desert Data.registry_id("minecraft:worldgen/biome", "minecraft:desert")

  defp chunk(status, sections, version \\ Schema.data_version()) do
    {:compound,
     %{
       "DataVersion" => {:int, version},
       "xPos" => {:int, -3},
       "zPos" => {:int, 7},
       "status" => {:string, status},
       "sections" => {:list, {:compound, sections}}
     }}
  end

  # 4 bits per index, 16 per long: every cell takes palette slot `slot`.
  defp filled(slot),
    do:
      :binary.copy(
        <<Enum.reduce(0..15, 0, &(&2 ||| slot <<< (&1 * 4)))::64>>,
        256
      )

  test "full chunks become 24 section specs; missing sections are air in plains" do
    section = %{
      "Y" => {:byte, 0},
      "block_states" =>
        {:compound,
         %{
           "palette" =>
             {:list,
              {:compound,
               [
                 %{"" => {:string, "minecraft:stone"}},
                 %{
                   "id" => {:string, "minecraft:oak_log"},
                   "properties" => {:compound, %{"axis" => {:string, "x"}}}
                 }
               ]}},
           "data" => {:long_array, filled(1)}
         }},
      "biomes" => {:compound, %{"palette" => {:list, {:string, ["minecraft:desert"]}}}}
    }

    light_only = %{"Y" => {:byte, 20}, "SkyLight" => {:byte_array, :binary.copy(<<255>>, 2048)}}

    assert {{:ok, %{chunk: {-3, 7}, sections: specs}}, cache} =
             Chunk.column(chunk("minecraft:full", [section, light_only]))

    assert length(specs) == 24
    stone = Blocks.default_state("stone")
    log = Blocks.state("oak_log", %{"axis" => "x"})
    assert Enum.at(specs, 4) == {[stone, log], filled(1), 4, [@desert], <<>>, 0}
    assert Enum.at(specs, 0) == {[0], <<>>, 0, [@plains], <<>>, 0}
    assert map_size(cache) == 2

    {:ok, blocks} = Storage.new(Valimc.Data.Grid.region_key({-3, 7}))
    assert :ok = Native.put_column(blocks.ref, -3, 7, specs)
    assert Storage.get(blocks, {-48, 0, 112}) == log
    assert Storage.get(blocks, {-48, -64, 112}) == 0
    assert {:ok, states, biomes} = Storage.dump_column(blocks, {-3, 7})
    assert byte_size(states) == 24 * 4096 * 2 and byte_size(biomes) == 24 * 4096 * 2
    assert binary_part(biomes, 4 * 8192, 2) == <<@desert::16>>
  end

  test "other statuses are skipped; bad data versions and palettes are errors" do
    assert {{:skip, "minecraft:noise"}, _} = Chunk.column(chunk("minecraft:noise", []))

    assert {{:error, {:older_data_version, 4000}}, _} =
             Chunk.column(chunk("minecraft:full", [], 4000))

    bad = fn states ->
      Chunk.column(
        chunk("minecraft:full", [%{"Y" => {:byte, 1}, "block_states" => {:compound, states}}])
      )
      |> elem(0)
    end

    assert bad.(%{"palette" => {:list, {:string, ["minecraft:not_a_block"]}}}) ==
             {:error, :unknown_block_state}

    assert bad.(%{"palette" => {:list, {:string, ["modded:block"]}}}) ==
             {:error, :unknown_block_state}

    assert bad.(%{"palette" => {:list, {:string, ["minecraft:stone", "minecraft:dirt"]}}}) ==
             {:error, :missing_section_data}

    assert bad.(%{
             "palette" =>
               {:list,
                {:compound,
                 [
                   %{
                     "id" => {:string, "minecraft:oak_log"},
                     "properties" => {:compound, %{"axis" => {:string, "w"}}}
                   }
                 ]}}
           }) == {:error, :unknown_block_state}
  end

  test "packed data that does not fit the palette is refused by the store" do
    {:ok, blocks} = Storage.new(Valimc.Data.Grid.region_key({-3, 7}))
    air = {[0], <<>>, 0, [@plains], <<>>, 0}
    short = {[1, 2], :binary.copy(<<0>>, 8), 4, [@plains], <<>>, 0}

    assert {:error, _} =
             Native.put_column(blocks.ref, -3, 7, [short | List.duplicate(air, 23)])

    assert {:error, _} = Native.put_column(blocks.ref, -3, 7, List.duplicate(air, 23))
  end

  # `BiomeManager.getBiome` (the quart whose fiddled corner is the closest), as
  # `Native.upscale_biomes/4` has it for every block of a chunk.
  defp zoom(seed, {x, y, z}) do
    corner = {(x - 2) >>> 2, (y - 2) >>> 2, (z - 2) >>> 2}
    {px, py, pz} = corner
    part = fn v -> (v - 2 &&& 3) / 4 end

    {_, quart} =
      Enum.min_by(
        for(i <- [0, 1], j <- [0, 1], k <- [0, 1], do: {i, j, k})
        |> Enum.map(fn {i, j, k} ->
          {cx, cy, cz} = quart = {px + i, py + j, pz + k}
          {fx, fy, fz} = fiddles(seed, [cx, cy, cz, cx, cy, cz])

          square =
            (part.(z) - k + fz) ** 2 + (part.(y) - j + fy) ** 2 + (part.(x) - i + fx) ** 2

          {square, quart}
        end),
        &elem(&1, 0)
      )

    quart
  end

  defp fiddles(seed, corners) do
    a = Enum.reduce(corners, seed, &next(&2, &1))
    b = next(a, seed)
    {fiddle(a), fiddle(b), fiddle(next(b, seed))}
  end

  defp next(value, by),
    do: long(value * long(value * 6_364_136_223_846_793_005 + 1_442_695_040_888_963_407) + by)

  defp fiddle(value), do: (Integer.mod(value >>> 24, 1024) / 1024 - 0.5) * 0.9

  defp long(value) do
    <<value::signed-64>> = <<value::64>>
    value
  end

  test "an older chunk's biomes per block come from the quarts around it" do
    :rand.seed(:exsss, {1, 2, 3})
    seed = -7_406_922_142_139_163_584
    {cx, cz} = chunk = {-3, 7}
    {first, count} = window = {-1, 2}
    noise = fn -> for _ <- 1..(count * 64), into: <<>>, do: <<:rand.uniform(60)::16>> end
    # The one to the south east was never made.
    around = Enum.map(0..7, fn _ -> noise.() end) ++ [<<>>]
    assert {:ok, sections} = Native.upscale_biomes(seed, chunk, window, around)
    <<hashed::little-signed-64, _::binary>> = :crypto.hash(:sha256, <<seed::little-64>>)

    at = fn {qx, qy, qz} ->
      {x, z} = {qx - cx * 4, qz - cz * 4}
      y = (qy - first * 4) |> max(0) |> min(count * 4 - 1)

      {quarts, x, z} =
        case Enum.at(around, div(x + 4, 4) * 3 + div(z + 4, 4)) do
          <<>> -> {Enum.at(around, 4), x |> max(0) |> min(3), z |> max(0) |> min(3)}
          quarts -> {quarts, x &&& 3, z &&& 3}
        end

      :binary.decode_unsigned(binary_part(quarts, (y * 16 + z * 4 + x) * 2, 2))
    end

    for {{palette, data, bits}, section} <- Enum.with_index(sections, first) do
      wanted =
        for y <- 0..15, z <- 0..15, x <- 0..15 do
          at.(zoom(hashed, {cx * 16 + x, section * 16 + y, cz * 16 + z}))
        end

      assert {palette, data} ==
               wanted |> Enum.map(&<<&1::16>>) |> IO.iodata_to_binary() |> Chunk.pack_reference(0)

      assert bits == length(Integer.digits(length(palette) - 1, 2))
    end

    assert {:error, :invalid_biomes} = Native.upscale_biomes(seed, chunk, window, [<<>>])
  end

  test "an upgraded chunk with only its biomes to make again is a full one" do
    names = ["minecraft:desert", "minecraft:plains"]
    # The desert is the lower half.
    halves = {:long_array, <<0xFFFFFFFF00000000::64>>}

    section = %{
      "Y" => {:byte, 0},
      "noise_biomes" => {:compound, %{"palette" => {:list, {:string, names}}, "data" => halves}}
    }

    upgraded = fn target, again ->
      {:compound, root} = chunk("minecraft:noise_biomes", [section])

      retrogen = %{
        "target_status" => {:string, target},
        "statuses_to_rerun" => {:list, {:string, again}}
      }

      {:compound, Map.put(root, "retrogen", {:compound, retrogen})}
    end

    tag = upgraded.("minecraft:full", ["minecraft:biomes"])
    assert {{:ok, %{noise: true}}, _} = Chunk.column(tag)

    assert binary_part(Chunk.noise(tag), 4 * 128, 128) ==
             :binary.copy(<<@desert::16>>, 32) <> :binary.copy(<<@plains::16>>, 32)

    assert {{:skip, "minecraft:terrain"}, _} =
             Chunk.column(upgraded.("minecraft:terrain", ["minecraft:biomes"]))

    assert {{:skip, "minecraft:noise_biomes"}, _} =
             Chunk.column(upgraded.("minecraft:full", ["minecraft:biomes", "minecraft:terrain"]))
  end
end
