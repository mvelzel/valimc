alias Valimc.Living.Burning
alias Valimc.Native
alias Valimc.World.{Blocks, BlockRules, View}
[path] = System.argv()

rows = :json.decode(File.read!(path))

kinds = %{
  "fire" => :fire,
  "soul_fire" => :soul_fire,
  "lava" => :lava,
  "water" => :water,
  "lava_cauldron" => :lava
}

BlockRules.native()
{:ok, cells} = Blocks.new({0, 0})

# The block rules' turn of each cell's state as a burning body goes out in it.
rows
|> Enum.flat_map(&Map.get(&1, "cells", []))
|> Enum.uniq()
|> Enum.each(fn state ->
  :ok = Blocks.put(cells, %{{0, 64, 0} => state})

  %{changes: [{{0, 64, 0}, after_state}]} =
    BlockRules.run(cells, [], %{actions: [{:douse, {0, 64, 0}, true}]}, [])

  Process.put({:doused, state}, after_state)

  if Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(state)) == "powder_snow" do
    %{changes: []} = BlockRules.run(cells, [], %{actions: [{:douse, {0, 64, 0}, false}]}, [])
  end
end)

for row <- rows do
  Process.put(:fire_contact_draws, 0)
  Process.put(:doused, [])

  random = fn ->
    Process.put(:fire_contact_draws, Process.get(:fire_contact_draws) + 1)
    row["increment"]
  end

  operations =
    if Map.has_key?(row, "pattern") do
      steps =
        for step <- String.split(row["pattern"], "|"),
            do: String.split(step, ",")

      # Each cauldron or powder snow in a cell of its own, in the order met.
      {steps, _} =
        Enum.map_reduce(steps, 0, fn step, cell ->
          Enum.map_reduce(step, cell, fn
            "powder_snow", cell -> {{:powder_snow, {cell, 64, 0}}, cell + 1}
            "cauldron" <> _, cell -> {{:cauldron, {cell, 64, 0}}, cell + 1}
            "snow_cauldron" <> _, cell -> {{:cauldron, {cell, 64, 0}}, cell + 1}
            kind, cell -> {Map.fetch!(kinds, kind), cell}
          end)
        end)

      {:ok, operations} = Burning.plan(steps)
      operations
    else
      alias Valimc.Physics.{CollisionContext, Kernel}
      alias Valimc.Data.PlayerPose
      states = Map.new(row["blocks"], fn [x, y, z, id] -> {{x, y, z}, id} end)
      vec = fn l -> l |> Enum.map(&(&1 * 1.0)) |> List.to_tuple() end

      paths =
        Enum.map(row["paths"], fn p ->
          {vec.(p["from"]), vec.(p["to"]), if(is_list(p["axis"]), do: vec.(p["axis"]))}
        end)

      feet = vec.(row["feet"])

      context =
        %{
          CollisionContext.entity(elem(feet, 1))
          | entity_present: true,
            fall_distance: row["fall"]
        }

      pose =
        Map.fetch!(
          %{"standing" => :standing, "crouching" => :crouching, "swimming" => :swimming},
          row["pose"]
        )

      body = {PlayerPose.id(pose), feet, false, row["spectator"], false}

      case Native.physics_player_parity(
             :touched,
             {Kernel.native(View.of(states), nil), paths, Kernel.context(context), body,
              {false, false, {0.0, 0.0, 0.0}, 0}}
           ) do
        {:ok, fires} ->
          {:ok, operations} = Burning.plan(fires.steps)
          for({source, amount} <- fires.immediate, do: {:damage, source, amount}) ++ operations

        error ->
          raise("Native geometry refused: #{inspect({row, error})}")
      end
    end

  {ticks, frozen, damage} =
    Enum.reduce(operations, {row["current"], 140, []}, fn operation, {ticks, frozen, damage} ->
      case operation do
        :clear_freeze ->
          {ticks, 0, damage}

        :fire_ignite ->
          {:ok, next} =
            Burning.fire(ticks, row["immune"], row["factor"], row["invulnerable"], random)

          {next.ticks, if(next.clear_freeze, do: 0, else: frozen), damage}

        :lava_ignite ->
          {:ok, next} =
            Burning.lava(ticks, row["immune"], row["factor"], row["invulnerable"])

          {next.ticks, if(next.clear_freeze, do: 0, else: frozen), damage}

        :lava_hurt ->
          {ticks, frozen, if(row["immune"], do: damage, else: damage ++ ["lava:4.0"])}

        {:damage, :in_fire, amount} ->
          {ticks, frozen, damage ++ ["in_fire:#{amount}"]}

        {:douse, {x, _, _}} ->
          if ticks > 0 and not row["immune"] and row["after"],
            do: Process.put(:doused, [x | Process.get(:doused)])

          {ticks, frozen, damage}

        :extinguish ->
          {:ok, next} = Burning.clear(ticks)
          {next, frozen, damage}
      end
    end)

  unless {ticks, frozen, damage, Process.get(:fire_contact_draws)} ==
           {row["next"], row["frozen"], row["damage"], row["draws"]},
         do: raise("Native ordered contact differs: #{inspect({row, ticks, frozen, damage})}")

  if row["after"] do
    changed =
      for {state, at} <- Enum.with_index(row["cells"]),
          do: if(at in Process.get(:doused), do: Process.get({:doused, state}), else: state)

    unless changed == row["after"],
      do: raise("Doused cells differ: #{inspect({row, changed})}")
  end
end

IO.puts(
  "PASS: #{length(rows)} native ordered fire/fluid callback and ServerPlayer ignition cases."
)
