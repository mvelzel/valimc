defmodule Valimc.PlayerKineticsTest do
  use ExUnit.Case, async: true
  alias Valimc.Player.{GameMode, Abilities, Input, Kinetics, Motion}
  alias Valimc.Native
  alias Valimc.Player.{MotionQuery, PoseQuery}
  alias Valimc.Data.PlayerPose

  defp player do
    %{
      x: 4.5,
      y: 64.0,
      z: 4.5,
      yaw: 0.0,
      entity_id: 1,
      pose: :standing,
      input: Input.loaded(%Input{}),
      abilities: Abilities.for_mode(:creative),
      game_mode: GameMode.new(:creative),
      motion: %Motion{}
    }
  end

  defp frame(changes \\ %{}) do
    blocks =
      for x <- 0..9,
          y <- 60..70,
          z <- 0..9,
          into: %{},
          do: {{x, y, z}, if(y < 64, do: 1, else: 0)}

    Valimc.World.View.of(Map.merge(blocks, changes))
  end

  test "Jump Boost changes packet power, bounds the jump query and fences only amplifier changes" do
    id = Valimc.Data.EffectTypes.id("jump_boost")

    p =
      Map.put(player(), :living, %Valimc.Living{effects: %{id => [{300, 1, false, true, true}]}})

    p = %{p | motion: %{p.motion | stride: {0.0, 1.0, true, nil}}}
    {:ok, body} = PlayerPose.geometry(:standing, {p.x, p.y, p.z})
    {:ok, result} = MotionQuery.run(p, %{p | y: 64.5}, 0, frame())
    assert result.kinetics.packet.velocity == {0.0, 0.6200000047683716, 0.0}
    shorter = %{p | living: %Valimc.Living{effects: %{id => [{299, 1, false, true, true}]}}}
    assert Kinetics.signature(p) == Kinetics.signature(shorter)
    high = %{p | living: %Valimc.Living{effects: %{id => [{300, 255, false, true, true}]}}}
    refute Kinetics.signature(p) == Kinetics.signature(high)

    query = fn player ->
      Native.physics_player_parity(
        :kinetic_query,
        {Valimc.Player.Kinetics.player(player), body.box, true}
      )
    end

    {:ok, ordinary} = query.(p)
    {:ok, expanded} = query.(high)
    assert elem(expanded, 4) > 91.0 and elem(expanded, 4) > elem(ordinary, 4) + 25

    assert Native.physics_player_parity(:jump, {{0.0, 2.0, 0.0}, 1.0, false, 0.0, 0}) ==
             {:ok, {0.0, 2.0, 0.0}}
  end

  test "packet paths are observed after travel, including crossed blocks outside the final body" do
    p = %{player() | x: 2.5}
    f = frame(%{{3, 64, 4} => 2362})
    target = %{p | x: 5.5}
    {:ok, result} = MotionQuery.run(p, target, 1, f)
    packet = result.kinetics.packet
    assert length(packet.paths) == 1 and packet.stuck_multiplier == {0.0, 0.0, 0.0}
    tick = result.kinetics.tick
    assert tick.reset_fall and elem(tick.stuck_multiplier, 0) == 0.25
    assert tick.paths == [] and length(result.motion.paths) == 1
    candidate = %{target | motion: result.motion}
    refute Kinetics.signature(target) == Kinetics.signature(candidate)

    {:ok, query} =
      Valimc.Player.Kinetics.player_query(Valimc.Player.Kinetics.player(candidate), nil)

    assert elem(query, 0) <= 2.2 and elem(query, 3) >= 5.8
    incomplete = %{f | supplied: Map.delete(f.supplied, {3, 64, 4})}
    assert {:error, {:missing_block, _}} = MotionQuery.run(p, target, 1, incomplete)
  end

  # `Entity.applyMovementEmissionAndPlaySound` (VMC-042d).
  test "past each whole block of its way a player steps, unless it sneaks or flies" do
    survival = %{game_mode: GameMode.new(:survival), abilities: Abilities.for_mode(:survival)}
    on = %Motion{on_ground: true, stride: {0.9, 1.0, true, {4, 63, 4}}}
    p = Map.merge(player(), Map.put(survival, :motion, on))
    walk = fn p -> MotionQuery.run(p, %{p | x: 4.75}, 1, frame()) end

    {:ok, stepped} = walk.(p)
    assert stepped.kinetics.packet.heard == {{1, 0}, nil}
    assert {walked, 2.0, true, {4, 63, 4}} = stepped.motion.stride
    assert_in_delta walked, 1.05, 1.0e-6
    assert stepped.kinetics.tick.heard == nil

    {:ok, sneaked} = walk.(%{p | input: %{p.input | shared_flags: 2}})
    assert sneaked.kinetics.packet.heard == nil
    assert {still, 1.0, true, _} = sneaked.motion.stride
    assert_in_delta still, 0.9, 1.0e-6

    {:ok, flown} = walk.(%{p | abilities: %{p.abilities | flying: true}})
    assert flown.kinetics.packet.heard == nil

    # What held it up before it was put elsewhere cannot be read, and fails nothing.
    far = %{p | motion: %{on | stride: {0.9, 1.0, true, {900, 63, 4}}}}
    assert {:ok, %{accepted: true, kinetics: %{packet: %{heard: {{1, 0}, nil}}}}} = walk.(far)
  end

  # `ServerPlayer.onGround` and `jumpFromGround` (VMC-042d).
  test "a rise is a jump off the server's ground, whatever its client said, and in deep water" do
    water = Valimc.Data.Blocks.default_state("water")
    deep = frame(Map.new(64..67, &{{4, &1, 4}, water}))

    rise = fn motion, f ->
      MotionQuery.run(%{player() | motion: motion}, %{player() | y: 64.3}, 0, f)
    end

    for f <- [frame(), deep] do
      {:ok, jump} = rise.(%Motion{stride: {0.0, 1.0, true, nil}}, f)

      assert {jump.jumped, jump.kinetics.packet.velocity} ==
               {true, {0.0, 0.41999998688697815, 0.0}}

      {:ok, risen} = rise.(%Motion{on_ground: true}, f)
      assert {risen.jumped, risen.kinetics.packet.velocity} == {false, {0.0, 0.0, 0.0}}
    end
  end

  # `Entity.getBlockSpeedFactor` with `mainSupportingBlockPos`.
  test "a level move is slowed by the block it stood on, not by the one it comes to" do
    sand = Valimc.Data.Blocks.default_state("soul_sand")
    motion = %Motion{velocity: {0.1, 0.0, 0.0}, stride: {0.0, 1.0, true, {4, 63, 4}}}
    p = %{player() | motion: motion}
    {:ok, left} = MotionQuery.run(p, %{p | x: 5.5}, 1, frame(%{{4, 63, 4} => sand}))
    assert_in_delta elem(left.kinetics.packet.velocity, 0), 0.04, 1.0e-8
    {:ok, met} = MotionQuery.run(p, %{p | x: 5.5}, 1, frame(%{{5, 63, 4} => sand}))
    assert elem(met.kinetics.packet.velocity, 0) == 0.1
  end

  # `Entity.doWaterSplashEffect`: water is met by a tick, not by the move into it.
  test "coming into water splashes once, as loud as the fall was fast" do
    water = Valimc.Data.Blocks.default_state("water")
    pool = frame(%{{4, 64, 4} => water})
    fall = %Motion{velocity: {0.0, -2.0, 0.0}, wet: false}
    into = fn p -> MotionQuery.run(p, %{p | y: 64.5}, 0, pool) end
    p = %{player() | y: 65.5, motion: fall}

    {:ok, wet} = into.(p)
    assert {wet.kinetics.packet.splash, wet.motion.wet, wet.ticked.wet} == {nil, false, true}
    assert_in_delta wet.kinetics.tick.splash, 0.4, 0.05

    # What it touched before its first tick is not known, and a spectator makes none.
    {:ok, joined} = into.(%{p | motion: %{fall | wet: nil}})
    assert {joined.kinetics.tick.splash, joined.ticked.wet} == {nil, true}
    gone = %{game_mode: GameMode.new(:spectator), abilities: Abilities.for_mode(:spectator)}
    {:ok, spectated} = into.(Map.merge(p, gone))
    assert {spectated.kinetics.tick.splash, spectated.ticked.wet} == {nil, true}

    # Water that comes over one at rest is met by its tick.
    {:ok, flooded} = PoseQuery.run(%{player() | motion: %Motion{wet: false}}, pool)
    assert flooded.kinetics.splash == 0.0
    {:ok, dry} = PoseQuery.run(%{player() | motion: %Motion{wet: true}}, frame())
    assert {dry.kinetics.splash, dry.ticked.wet} == {nil, false}
  end

  # `BubbleColumnBlock.entityInside` (VMC-042d): the column's open top.
  test "the open top of a bubble column raises bubbles, not for one that flies" do
    column = Valimc.Data.Blocks.default_state("bubble_column")
    p = %{player() | game_mode: GameMode.new(:survival), abilities: Abilities.for_mode(:survival)}
    {:ok, open} = PoseQuery.run(p, frame(%{{4, 63, 4} => column, {4, 64, 4} => column}))
    assert open.kinetics.bubbles == [{4, 64, 4}]
    under = Map.new(63..66, &{{4, &1, 4}, column})
    {:ok, deep} = PoseQuery.run(p, frame(under))
    assert deep.kinetics.bubbles == []
    flying = %{p | abilities: %{Abilities.for_mode(:creative) | flying: true}}
    {:ok, above} = PoseQuery.run(flying, frame(%{{4, 64, 4} => column}))
    assert above.kinetics.bubbles == []
  end

  test "a spectator flies into cells not loaded as vanilla's noPhysics; others fail closed" do
    spectator = %{
      player()
      | game_mode: GameMode.new(:spectator),
        abilities: Abilities.for_mode(:spectator)
    }

    # Beyond the frame's x 0..9 no cell is readable.
    target = %{spectator | x: 12.5, y: 66.0}
    assert {:ok, %{accepted: true} = result} = MotionQuery.run(spectator, target, 0, frame())
    assert result.moved == {12.5, 66.0, 4.5} and result.landing == nil

    assert {:error, {:missing_block, _}} =
             MotionQuery.run(player(), %{player() | x: 12.5, y: 66.0}, 0, frame())

    assert {:ok, _} = PoseQuery.run(%{target | motion: result.ticked}, frame())
  end

  test "sneaking backs off an edge after slowing is consumed, and reads the ground it needs" do
    p = player()
    p = %{p | input: %{p.input | shared_flags: 2}, motion: %{p.motion | on_ground: true}}
    removed = for x <- 5..9, z <- 0..9, into: %{}, do: {{x, 63, z}, 0}
    f = frame(removed)
    {:ok, guarded} = MotionQuery.run(p, %{p | x: p.x + 1.0}, 1, f)
    assert elem(guarded.moved, 0) > 5.2 and elem(guarded.moved, 0) < 5.3
    stuck = %{p | motion: %{p.motion | stuck_multiplier: {0.25, 0.05000000074505806, 0.25}}}
    {:ok, slowed} = MotionQuery.run(stuck, %{p | x: p.x + 1.0}, 1, f)
    assert slowed.moved == {4.75, 64.0, 4.5}
    missing = %{f | supplied: Map.delete(f.supplied, {4, 63, 4})}

    assert {:error, {:missing_block, _}} =
             MotionQuery.run(p, %{p | x: p.x + 0.1}, 1, missing)
  end

  test "a resting tick on the floor evolves only kinetic fields, never displacement or fall" do
    p = player()
    p = %{p | motion: %{p.motion | fall_distance: 2.75, known_movement: {0.1, 0.0, 0.0}}}
    f = frame()

    p =
      Enum.reduce(1..3, p, fn _, p ->
        {:ok, result} = PoseQuery.run(p, f)
        %{p | motion: result.ticked}
      end)

    assert p.y == 64.0
    assert p.motion.physical_ground and p.motion.settled
    assert elem(p.motion.velocity, 1) < -0.078
    assert p.motion.fall_distance == 2.75
    assert p.motion.known_movement == {0.1, 0.0, 0.0}
  end

  test "dry climbing caps before collision and resets fall only on the logical tick" do
    p = player()
    p = %{p | y: 65.2, motion: %{p.motion | velocity: {0.7, -2.0, 0.0}, fall_distance: 5.0}}
    f = frame(%{{4, 65, 4} => 7308})
    {:ok, rest} = PoseQuery.run(p, f)
    assert_in_delta elem(rest.kinetics.velocity, 0), 0.15000000596046448 * 0.91, 1.0e-8
    assert_in_delta elem(rest.kinetics.velocity, 1), -0.225400010, 1.0e-8
    assert rest.kinetics.reset_fall and rest.ticked.fall_distance == 0.0
    {:ok, still} = MotionQuery.run(p, p, 0, f)
    assert still.motion.fall_distance == 5.0
  end

  # VMC-043j3, `HoneyBlock.entityInside` on a player.
  test "the side of a honey block slows a falling player and ends its fall" do
    honey = Valimc.Data.Blocks.default_state("honey_block")
    f = frame(%{{5, 65, 4} => honey})
    p = player()

    p = %{
      p
      | x: 4.7625,
        y: 65.5,
        motion: %{p.motion | velocity: {0.1, -0.4, 0.2}, fall_distance: 5.0}
    }

    {:ok, slid} = PoseQuery.run(p, f)
    assert slid.kinetics.honey == {5, 65, 4}
    assert_in_delta elem(slid.ticked.velocity, 1), -0.13 * 0.98, 1.0e-7
    # -0.05 over what it fell by, 0.4.
    assert_in_delta elem(slid.ticked.velocity, 2), 0.2 * 0.91 * 0.125, 1.0e-7
    assert slid.ticked.fall_distance == 0.0
    refute slid.kinetics.settled

    for away <- [
          %{p | x: 4.6},
          %{p | y: 66.95, motion: %{p.motion | velocity: {0.0, -0.1, 0.0}}},
          %{p | motion: %{p.motion | velocity: {0.0, 0.1, 0.0}}}
        ] do
      {:ok, free} = PoseQuery.run(away, f)
      assert free.kinetics.honey == nil and free.ticked.fall_distance == 5.0
    end
  end

  test "known movement survives its tick boundary, then an idle client tick clears it" do
    motion = Motion.accept(%Motion{}, {0.2, -0.5, 0.0}, 2, false)
    motion = Motion.finish_tick(motion)
    assert motion.known_movement == {0.2, -0.5, 0.0}
    refute motion.received
    idle = Motion.finish_tick(motion)
    assert idle.known_movement == {0.0, 0.0, 0.0}
    assert idle.fall_distance == motion.fall_distance
    assert idle.horizontal_collision
  end
end
