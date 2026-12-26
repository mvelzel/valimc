defmodule Valimc.Entity.Combat do
  @moduledoc """
  The one hurt path for what a store holds (VMC-037n): `hurt/3` resolves a
  hit on a body of a store (melee, explosions, falling blocks, projectiles)
  and applies it. A mob's hit is its section's (`LivingEntity.hurtServer`,
  VMC-081d): the change carries its new row and events. A shulker bullet
  breaks, an end crystal explodes and a boat wears until it breaks
  (VMC-046a1); other bodies take no damage.
  `mob_hit/3` is a mob's melee hit on a target, from its section.

  A hit is `%{source, amount}` and optionally `attacker` and `direct` (the
  living entity that caused it and the entity that dealt it, `%{uuid,
  entity_id, player, type, mainhand}`), `position` (where knockback points
  away from; none gives a random direction), `direction` (a projectile's:
  the knockback's `{xd, zd}`, which it is pushed against) and, for an attack,
  `extra_knockback`, `{power, {xd, zd}}` applied when the hit hurts
  (`causeExtraKnockback`), `lift`, a throw up after a hurt, and
  `post_attack` (VMC-037q): the enchantments' post-attack effects run, and
  a hurt mob's outcome holds those on the attacker (`Living.Enchant`
  actions) as `post_attack`.
  """
  alias Valimc.Entity.{Body, Store, Tags, Vehicle}
  alias Valimc.Living.DamageSource

  @doc """
  Hurt body `id` of `store`: `{:ok, store, outcome}` with `outcome.hurt`
  (whether it took the hit), and for a hurt mob `full`, `died`, its health
  before and after. `{:error, :missing_entity}` for no such body.
  """
  def hurt(store, id, hit) do
    case store.entries[id] do
      nil ->
        {:error, :missing_entity}

      %{revision: revision} = entry ->
        {change, outcome} = resolve(entry, hit)

        with {:ok, store} <- Store.change_entry(store, id, revision, change),
             do: {:ok, store, outcome}
    end
  end

  @doc """
  Resolve a hit on an authoritative entry once, returning the store change
  and its admission outcome. The owner applies it at the entry's revision;
  siblings project the same result and deliver that fenced change before the
  group cuts its frame. No sound/random draw or hurt is repeated on delivery.
  """
  # A native mob (VMC-081d): its section resolves the hit now; the change
  # carries its new row and events.
  def resolve(%{kind: :mob, native: ref, entity: entity}, hit) when ref != nil do
    case Valimc.Native.mob_section_hurt(ref, entity.entity_id, hit) do
      {:ok,
       {{true, full, died, previous, health, spared, {post, around}}, events, {position, row}}} ->
        {{:native, position, row, events},
         %{
           hurt: true,
           full: full,
           died: died,
           previous: previous,
           health: health,
           spared: spared,
           post_attack: post,
           enchanted: around
         }}

      {:ok, {{false, _, _, _, _, _, _}, events, {position, row}}} ->
        {{:native, position, row, events}, %{hurt: false}}

      {:error, _} ->
        {:keep, %{hurt: false}}
    end
  end

  # A shulker's bullet is broken by any hit (`ShulkerBullet.hurtServer`).
  def resolve(%{kind: :object, body: %Body{type: "minecraft:shulker_bullet"}, entity: e}, _hit),
    do:
      {:remove,
       %{
         hurt: true,
         previous: 0.0,
         health: 0.0,
         feedback: Valimc.Entity.ShulkerBullet.feedback(:hurt, {e.x, e.y, e.z})
       }}

  def resolve(%{body: %Body{type: "minecraft:end_crystal"} = body, entity: e}, hit) do
    if Valimc.Entity.EndCrystal.hurt?(body, hit) do
      {:remove,
       %{
         hurt: true,
         previous: 0.0,
         health: 0.0,
         crystal: {e.x, e.y, e.z},
         explode: Valimc.Entity.EndCrystal.explodes?(hit)
       }}
    else
      {:keep, %{hurt: false}}
    end
  end

  # `VehicleEntity.hurtServer`: a creative player removes it at once, and it
  # leaves no item unless the hit broke it.
  def resolve(%{body: %Body{data: %{hurt_dir: _}} = body}, hit) do
    if Tags.spared?(body.preserved, hit.source, hit[:attacker]),
      do: {:keep, %{hurt: false}},
      else: struck(body, hit)
  end

  def resolve(%{}, _hit), do: {:keep, %{hurt: false}}

  defp struck(body, hit) do
    creative = get_in(hit, [:attacker, :creative]) == true
    {data, gone} = Vehicle.struck(body, hit.amount, source(hit, creative))

    # `Player.causeExtraKnockback` of what isn't living.
    body =
      case hit[:extra_knockback] do
        {power, {xd, zd}} when power > 0 -> Body.push(body, {-xd * power, 0.1, -zd * power})
        _ -> body
      end

    change =
      if gone,
        do: {:break, Vehicle.drops(body, not creative)},
        else: {:body, %{body | data: data}, []}

    {change, %{hurt: true, previous: 0.0, health: 0.0}}
  end

  # A projectile lights TNT while it burns, whatever its damage's type
  # (`MinecartTNT.damageSourceIgnitesTnt`).
  defp source(%{projectile: true} = hit, creative),
    do: %{
      creative: creative,
      by: hit[:attacker],
      ignites: hit[:ignite] != nil or DamageSource.is?(hit.source, :is_fire),
      arrow: hit[:burning_arrow]
    }

  defp source(%{source: source} = hit, creative),
    do: %{
      creative: creative,
      by: hit[:attacker],
      ignites: DamageSource.is?(source, :is_fire) or DamageSource.is?(source, :is_explosion)
    }

  @doc """
  `Mob.doHurtTarget`'s hit of mob `id` on a target of entity type
  `target_type` (a player for VMC-041a's melee goal): its attack damage after
  its weapon's enchantments, its knockback, the death message's killer, from
  its position. `{:ok, hit}` or `{:error, reason}` for no living mob.
  """
  def mob_hit(store, id, target_type) do
    case store.entries[id] do
      # A native mob's (VMC-081d), from its section.
      %{kind: :mob, native: ref} when ref != nil ->
        with {:ok, hit} <- Valimc.Native.mob_section_mob_hit(ref, id, target_type),
             do: {:ok, %{hit | source: DamageSource.new(hit.source)}}

      _ ->
        {:error, :missing_entity}
    end
  end
end
