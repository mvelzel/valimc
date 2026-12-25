# Spear parity (VMC-037q): ValiMC's jab and charge on every `CombatOracle
# spears` case equal vanilla's. The bodies hit along the look
# (`Living.Spear.segment/4`, `hits/5`), what each stab deals
# (`Spear.stab/5`, the charge's `conditions/4` and `charge_damage/3`) through
# the one hurt path (`Entity.Combat.hurt/3` with a stab), and Lunge's
# `post_piercing_attack` effects: each zombie's health and motion, the
# player's motion and exhaustion, the sounds and particles, the magic
# critical hits and the spear's wear. The oracle's player is no
# `ServerPlayer`, so player predicates (Lunge's food and game mode) do not
# match it and creative play still wears the spear; both are mirrored here
# (the predicates themselves are `enchantment_effects`').
alias Valimc.Data.{EntityTypes, Float32}
alias Valimc.Entity.{Body, Combat, Store}
alias Valimc.Living.{Attributes, Enchant, Health, Melee, Spear, Weapons}
alias Valimc.Physics.Clip
alias Valimc.Protocol.{ItemStack, ItemTypes}
[path] = System.argv()
cases = path |> File.read!() |> JSON.decode!() |> Map.fetch!("spears")

defmodule CheckSpears do
  def stack(json),
    do: %ItemStack{
      item_id: ItemTypes.id(json["item"]),
      count: 1,
      components:
        if(json["enchantments"] == %{},
          do: %{},
          else: %{"minecraft:enchantments" => json["enchantments"]}
        )
    }

  def attribute(stack, name) do
    modifiers = for {^name, id, a, op} <- Weapons.modifiers(stack, :mainhand), do: {id, a, op}
    Attributes.value(name, Weapons.player_base(name), modifiers)
  end

  def store, do: %{Store.new() | native: Valimc.Entity.NativeMobs.new({0, 0})}

  def health(store, id) do
    {value, _, _, _, _, _} = Valimc.Native.mob_section_oracle_health(store.native.ref, id)
    value
  end

  # A zombie of 100 health at `position`, 64 blocks into region {0, 0}.
  def zombie(store, uuid, [x, y, z], ground) do
    {:ok, body} = Body.new("minecraft:zombie")
    {:ok, health} = Health.restore(nil, 100.0)

    mob = %{
      body.mob
      | living: %{body.mob.living | health: health},
        attributes: %{"minecraft:max_health" => %{base: 100.0, modifiers: []}}
    }

    body = %{body | mob: mob, on_ground: ground}

    {:ok, store, {_, id, _}} =
      Store.create_record(store, {0, 0}, Store.body_record(body, uuid, {x + 64.0, y, z + 64.0}))

    {store, id}
  end

  def box([x, y, z]), do: {x - 0.3, y, z - 0.3, x + 0.3, y + 1.95, z + 0.3}

  def close?({a, b, c}, [x, y, z], e \\ 1.0e-9),
    do: abs(a - x) < e and abs(b - y) < e and abs(c - z) < e
end

# A blow of a player with `weapon` at a zombie.
met = fn weapon ->
  me = Enchant.entity(type_id: EntityTypes.id("minecraft:player"))
  source = Valimc.Living.DamageSource.new(Weapons.damage_type(weapon, :player_attack))

  %{
    this: Enchant.entity(type_id: EntityTypes.id("minecraft:zombie")),
    attacker: me,
    direct: me,
    damage: {Valimc.Living.DamageSource.id(source), true}
  }
end

eye = {0.5, 64.0 + Float32.round(1.62), 0.5}

failures =
  for row <- cases, reduce: [] do
    failures ->
      weapon = CheckSpears.stack(row["weapon"])
      enchantments = Enchant.levels(weapon)
      met = met.(weapon)
      mode = if row["creative"], do: :creative, else: :survival
      [kx, ky, kz] = row["known"]
      known = {kx, ky, kz}
      look = Clip.view_vector(row["pitch"], row["yaw"])
      speed = CheckSpears.attribute(weapon, "minecraft:attack_speed")
      damage = CheckSpears.attribute(weapon, "minecraft:attack_damage")
      kinetic = Weapons.kinetic(weapon)
      charge = row["kind"] == "charge"

      cannot =
        Melee.too_weak?(Weapons.minimum_charge(weapon), row["ticker"], speed, 5)

      reach =
        Spear.reach(
          Weapons.attack_range(weapon),
          mode,
          Valimc.Living.Interaction.entity_range(%{
            game_mode: Valimc.Player.GameMode.new(mode),
            living: %Valimc.Living{}
          })
        )

      {from, to} = Spear.segment(eye, look, known, reach)

      {store, ids} =
        row["targets"]
        |> Enum.with_index()
        |> Enum.reduce({CheckSpears.store(), []}, fn {t, i}, {store, ids} ->
          {store, id} = CheckSpears.zombie(store, <<i + 1::128>>, t["position"], t["ground"])
          {store, ids ++ [id]}
        end)

      bodies =
        for {t, i} <- Enum.with_index(row["targets"]), do: {i, CheckSpears.box(t["position"])}

      used = row["used"] - kinetic.delay

      stabs =
        cond do
          charge and used < 0 ->
            []

          charge ->
            for i <- Spear.hits(from, to, elem(reach, 2), bodies),
                not (i == 0 and row["stabbed"] in 0..(kinetic.contact_cooldown - 1)),
                t = Enum.at(row["targets"], i),
                [sx, sy, sz] = t["speed"],
                {attacker, relative} = Spear.speeds(look, known, {sx, sy, sz}),
                c = Spear.conditions(kinetic, used, attacker, relative),
                c.damage or c.knockback or c.dismount,
                do:
                  {i,
                   Spear.charge_damage(
                     Weapons.player_base("minecraft:attack_damage"),
                     kinetic,
                     relative
                   ), true, c.damage, c.knockback}

          cannot ->
            []

          true ->
            piercing = Weapons.piercing(weapon)

            for i <- Spear.hits(from, to, elem(reach, 2), bodies),
                do: {i, damage, false, true, piercing.knockback}
        end

      strength = Melee.strength(row["ticker"], speed)
      facing = Melee.facing(row["yaw"])

      me = %{
        uuid: <<9::128>>,
        entity_id: 9,
        player: true,
        type: "minecraft:player",
        mainhand: weapon
      }

      knockback =
        Float32.round(
          Enchant.value(
            :knockback,
            enchantments,
            met,
            Float32.round(CheckSpears.attribute(weapon, "minecraft:attack_knockback"))
          ) / 2.0
        )

      {store, affected} =
        Enum.reduce(stabs, {store, []}, fn {i, base, using, dealt, knocks}, {store, affected} ->
          enchanted = Enchant.value(:damage, enchantments, met, Float32.round(base))
          {amount, magic} = Spear.stab(Float32.round(base), enchanted, strength, using, dealt)

          request = %{
            source: Valimc.Living.DamageSource.new(Weapons.damage_type(weapon, :player_attack)),
            amount: amount,
            attacker: me,
            direct: me,
            position: {64.5, 64.0, 64.5},
            extra_knockback: {knockback, facing},
            post_attack: true,
            stab: {dealt, knocks}
          }

          {:ok, store, outcome} = Combat.hurt(store, Enum.at(ids, i), request)

          if outcome.hurt or knocks,
            do: {store, affected ++ [{magic, outcome}]},
            else: {store, affected}
        end)

      survival = mode != :creative

      exhaustion =
        if survival, do: Float32.round(0.1 * length(affected)), else: 0.0

      particles =
        for {_, %{hurt: true, previous: p, health: h}} <- affected,
            actual = Float32.round(p - h),
            actual > 2.0,
            do: "minecraft:damage_indicator:#{trunc(actual * 0.5)}"

      wear = length(affected)

      {velocity, exhaustion, wear, lunge} =
        if charge or cannot do
          {{0.0, 0.0, 0.0}, exhaustion, wear, []}
        else
          view = Enchant.entity(type_id: EntityTypes.id("minecraft:player"))

          actions =
            Enchant.entity_hook(:post_piercing_attack, enchantments, %{this: view})

          Enum.reduce(actions, {{0.0, 0.0, 0.0}, exhaustion, wear, []}, fn
            {:impulse, d, s, m}, {_, e, w, l} ->
              {Spear.impulse(d, s, m, row["pitch"], row["yaw"]), e, w, l}

            {:exhaustion, a}, {v, e, w, l} ->
              {v, if(survival, do: Float32.round(e + a), else: e), w, l}

            {:item_damage, n}, {v, e, w, l} ->
              {v, e, w + n, l}

            {:sound, name, _, _}, {v, e, w, l} ->
              {v, e, w, l ++ [name]}

            _, acc ->
              acc
          end)
        end

      piercing = Weapons.piercing(weapon)

      sounds =
        cond do
          charge or cannot -> []
          stabs != [] and affected != [] -> lunge ++ [piercing.hit_sound, piercing.sound]
          true -> lunge ++ [piercing.sound]
        end

      expected_sounds =
        Enum.reject(row["sounds"], &String.starts_with?(&1, "minecraft:entity.zombie."))

      after_ok =
        Enum.zip(ids, row["after"])
        |> Enum.all?(fn {id, a} ->
          CheckSpears.health(store, id) == Float32.round(a["health"]) and
            CheckSpears.close?(store.entries[id].body.velocity, a["velocity"])
        end)

      ok =
        cannot == row["cannot_attack"] and after_ok and
          CheckSpears.close?(velocity, row["velocity"]) and
          abs(exhaustion - row["exhaustion"]) < 1.0e-6 and
          sounds == expected_sounds and particles == row["particles"] and
          Enum.count(affected, fn {m, _} -> m > 0.0 end) == row["magic"] and
          wear == row["weapon_after"]["damage"]

      if ok,
        do: failures,
        else: [
          {row,
           %{
             stabs: stabs,
             reach: reach,
             segment: {from, to},
             health: Enum.map(ids, &CheckSpears.health(store, &1)),
             velocities: Enum.map(ids, &store.entries[&1].body.velocity),
             velocity: velocity,
             exhaustion: exhaustion,
             sounds: sounds,
             particles: particles,
             wear: wear
           }}
          | failures
        ]
  end

case failures do
  [] ->
    jabs = Enum.count(cases, &(&1["kind"] == "jab"))
    IO.puts("PASS: #{length(cases)} spear cases (#{jabs} jabs, #{length(cases) - jabs} charges)")

  _ ->
    for {row, actual} <- Enum.take(Enum.reverse(failures), 4) do
      IO.puts(
        "FAIL: #{inspect(row, limit: :infinity)}\n  got #{inspect(actual, limit: :infinity)}"
      )
    end

    raise "#{length(failures)} of #{length(cases)} spear cases differ"
end
