defmodule Valimc.AnvilRaidsTest do
  @moduledoc """
  Vanilla's `raids` saved data (VMC-044e1): ValiMC's raid records written as
  the file and read back with their saved fields, and an entity's `RaidId`
  renumbered for export (its riders' too) or dropped with its raid. The
  `raids` stage checks the file against vanilla's codec.
  """
  use ExUnit.Case, async: true
  alias Valimc.Native
  alias Valimc.Storage.Anvil.Raids

  setup do
    dir = Path.join(System.tmp_dir!(), "valimc-anvil-raids-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  defp raid(n, center) do
    record = Native.raid_new(Raids.uuid_of(n), center, 2)

    %{
      record
      | started: true,
        active: true,
        ticks_active: 1200 + n,
        omen_level: 2,
        groups_spawned: 3,
        cooldown: 120,
        post_raid: 0,
        total_health: 84.5,
        groups: 5,
        status: :ongoing,
        heroes: [<<n::128>>]
    }
  end

  @saved [
    :id,
    :center,
    :started,
    :active,
    :ticks_active,
    :omen_level,
    :groups_spawned,
    :cooldown,
    :post_raid,
    :total_health,
    :groups,
    :status,
    :heroes
  ]

  test "a written raids file reads back as the same raids", ctx do
    raids = [raid(2, {10, 64, -20}), %{raid(1, {-300, 70, 5}) | status: :victory}]
    assert {:ok, []} = Raids.read(ctx.dir)

    :ok = Raids.write(Path.join(ctx.dir, Raids.path()), raids, 0)
    assert {:ok, back} = Raids.read(ctx.dir)

    # An import names vanilla's raids by `uuid_of/1` of the export's numbers,
    # given in id order.
    {_, ids} = Raids.to_nbt(raids, 0)
    by_number = Map.new(ids, fn {uuid, n} -> {Raids.uuid_of(n), uuid} end)

    for read <- back do
      original = Enum.find(raids, &(&1.id == by_number[read.id]))
      assert Map.take(%{read | id: original.id}, @saved) == Map.take(original, @saved)
      assert read.bar.players == [] and read.spawn_pos == nil and read.members == []
    end

    assert length(back) == 2
  end

  test "a raider's RaidId follows its raid's export number or goes with it" do
    kept = raid(7, {0, 64, 0})
    {_, ids} = Raids.to_nbt([kept], 0)

    rider = {:compound, %{"id" => {:string, "minecraft:pillager"}, "RaidId" => {:int, 9}}}

    ravager =
      {:compound,
       %{
         "id" => {:string, "minecraft:ravager"},
         "RaidId" => {:int, 7},
         "Passengers" => {:list, {:compound, [elem(rider, 1)]}}
       }}

    assert {:compound, fields} = Raids.remap(ravager, ids)
    assert fields["RaidId"] == {:int, 1}
    assert {:list, {:compound, [passenger]}} = fields["Passengers"]
    refute Map.has_key?(passenger, "RaidId")

    plain = {:compound, %{"id" => {:string, "minecraft:cow"}}}
    assert Raids.remap(plain, ids) == plain
  end
end
