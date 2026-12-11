defmodule Valimc.EvokerVexTest do
  @moduledoc """
  What the illager stage does not replay of evokers, their fangs and vexes
  (VMC-044d3, VMC-044d4): a vex saved and loaded keeps its owner, bound spot
  and life; fangs keep their owner and warmup; the fangs' ally rule; and the
  synced spell and vex flags.
  """
  use ExUnit.Case, async: true

  alias Valimc.Data.JavaRandom
  alias Valimc.Entity.{Body, EvokerFangs, MobFacts, Store}
  alias Valimc.Native
  alias Valimc.Protocol.EntityPackets

  setup_all do
    MobFacts.install!()
    :ok
  end

  @evoker <<7::64, 0::64>>

  # A body through a native section and a save: inserted, recorded, written
  # as the region storage writes it, read back and inserted again.
  defp reload(body) do
    ref = Native.mob_section_oracle_new()
    record = Store.body_record(body, <<1::128>>, {0.5, 65.0, 0.5})
    {:ok, [_]} = Native.mob_section_insert(ref, [{1, record}], false)
    [saved] = Native.mob_section_records(ref, [1])
    saved = saved |> :erlang.term_to_binary() |> :erlang.binary_to_term()
    again = Native.mob_section_oracle_new()
    {:ok, [_]} = Native.mob_section_insert(again, [{1, saved}], false)
    [loaded] = Native.mob_section_records(again, [1])
    {:ok, body} = Body.restore(loaded)
    body
  end

  test "a reloaded vex keeps its owner, bound spot and life" do
    {:ok, vex} = Body.new("minecraft:vex")

    vex = %{
      vex
      | data: %{vex.data | owner: @evoker, bound_pos: {3, 66, -2}, life_ticks: 412},
        mob: %{vex.mob | ai: %{random: JavaRandom.new(5)}}
    }

    loaded = reload(vex)
    assert loaded.data.owner == @evoker
    assert loaded.data.bound_pos == {3, 66, -2}
    assert loaded.data.life_ticks == 412
    assert loaded.data.charging == false
  end

  test "a vex without an owner or limit stays so" do
    {:ok, vex} = Body.new("minecraft:vex")
    loaded = reload(%{vex | mob: %{vex.mob | ai: %{random: JavaRandom.new(5)}}})
    assert loaded.data.owner == nil
    assert loaded.data.bound_pos == nil
    assert loaded.data.life_ticks == nil
  end

  test "an evoker keeps its spell timer" do
    {:ok, evoker} = Body.new("minecraft:evoker")

    evoker = %{
      evoker
      | data: %{evoker.data | spell_ticks: 37, spell: 2},
        mob: %{evoker.mob | ai: %{random: JavaRandom.new(5)}}
    }

    loaded = reload(evoker)
    assert loaded.data.spell_ticks == 37
  end

  test "saved fangs keep their owner and warmup" do
    owner = %{uuid: @evoker, id: 7, player: false, type: "minecraft:evoker"}
    fangs = EvokerFangs.new(owner, 57.29578, 6)
    record = Store.body_record(fangs, <<2::128>>, {1.5, 64.0, 0.5})
    record = record |> :erlang.term_to_binary() |> :erlang.binary_to_term()
    {:ok, loaded} = Body.restore(record)
    assert loaded.type == "minecraft:evoker_fangs"
    assert loaded.data.owner == owner
    assert loaded.data.warmup == 6
    assert loaded.yaw == 57.29578
  end

  describe "the fangs' allies (`Evoker.considersEntityAsAlly`)" do
    @owner %{uuid: @evoker, id: 7, player: false, type: "minecraft:evoker"}
    @pillager %{uuid: <<8::64, 0::64>>, type: "minecraft:pillager"}

    defp vex(owner), do: %{uuid: <<9::64, 0::64>>, type: "minecraft:vex", owner: owner}

    test "illager friends, its vexes and an illager friend's" do
      living = [@pillager]
      assert EvokerFangs.allied?(@owner, @pillager, living)
      assert EvokerFangs.allied?(@owner, vex(@evoker), living)
      assert EvokerFangs.allied?(@owner, vex(@pillager.uuid), living)
    end

    test "not a vex owned by no one, by one not present, or anything else" do
      refute EvokerFangs.allied?(@owner, vex(nil), [])
      refute EvokerFangs.allied?(@owner, vex(@pillager.uuid), [])
      refute EvokerFangs.allied?(@owner, %{uuid: <<10::128>>, type: "minecraft:cow"}, [])
      refute EvokerFangs.allied?(@owner, %{uuid: <<11::128>>, type: "minecraft:player"}, [])
      refute EvokerFangs.allied?(nil, @pillager, [])
    end
  end

  test "the spell and vex flags go out as bytes" do
    {_, payload} = EntityPackets.metadata(5, [{:spellcaster_spell, 2}, {:vex_flags, 1}])
    binary = IO.iodata_to_binary(payload)
    assert binary =~ <<17, 0, 2>>
    assert binary =~ <<16, 0, 1>>
  end
end
