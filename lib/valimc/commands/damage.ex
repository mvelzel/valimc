defmodule Valimc.Commands.Damage do
  @moduledoc """
  `/damage` (`DamageCommand`, VMC-053q4): one hit on a player or a body, as
  its session or its section takes any other (`Player.Hurt`, `Entity.Combat`).
  A hit that hurt nobody is `commands.damage.invulnerable`. Dropped items and
  experience orbs take no hits yet, so they are invulnerable here.
  """
  alias Valimc.Commands.{EntityData, Feedback, Remote, Source, Targets}
  alias Valimc.Data.EntityTypes
  alias Valimc.Entity.NativeBody
  alias Valimc.Living.DamageSource
  alias Valimc.Protocol.DamageTypes
  alias Valimc.Text
  alias Valimc.Text.Error
  alias Valimc.World.Region

  def damage(%{"target" => target, "amount" => amount} = arguments, source) do
    type = Map.get(arguments, "damageType", "minecraft:generic")
    target = Targets.single_any(source, target)
    hit = hit(arguments, type, amount, source)

    hurt =
      if match?(%{kind: :body}, target),
        do: EntityData.owned(target.section, &Region.hurt_entity(&1, target.uuid, hit)),
        else: Remote.run!(target, {:hurt, hit})

    case hurt do
      {:ok, %{hurt: true}} ->
        text = [amount, Source.display_name(target)]
        Feedback.success(source, Text.translatable("commands.damage.success", text))
        1

      _ ->
        Error.fail!("commands.damage.invulnerable")
    end
  end

  defp hit(arguments, type, amount, source) do
    hit = %{source: DamageSource.new(DamageTypes.named(type)), amount: amount}

    case arguments do
      %{"location" => location} ->
        Map.put(hit, :position, Source.position(source, location))

      %{"entity" => selector} ->
        direct = Targets.single_any(source, selector)
        cause = arguments["cause"]
        cause = if cause, do: Targets.single_any(source, cause), else: direct

        hit
        |> Map.put(:position, {direct.x, direct.y, direct.z})
        |> Map.put(:direct, dealer(direct))
        |> then(&if(living?(cause), do: Map.put(&1, :attacker, dealer(cause)), else: &1))

      _ ->
        hit
    end
  end

  defp living?(%{kind: :body, type: type}), do: EntityTypes.living?(type)
  defp living?(_player), do: true

  defp dealer(%{kind: :body} = body) do
    view = Enum.find(Valimc.World.section_entities(body.section), &(&1.uuid == body.uuid))

    %{
      uuid: body.uuid,
      entity_id: body.entity_id,
      player: false,
      type: body.type,
      mainhand: NativeBody.equipment(view && Map.get(view, :body))[:mainhand]
    }
  end

  defp dealer(player),
    do: %{
      uuid: player.uuid,
      entity_id: player.entity_id,
      player: true,
      name: player.name,
      creative: player.game_mode.current == :creative,
      type: "minecraft:player",
      mainhand: nil
    }
end
