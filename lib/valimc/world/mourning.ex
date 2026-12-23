defmodule Valimc.World.Mourning do
  @moduledoc """
  What a tame animal's owner reads of its death (`TamableAnimal.die`,
  VMC-043g): its death message, to its owner alone while it is online and the
  `show_death_messages` rule holds.
  """
  alias Valimc.Living.DamageSource
  alias Valimc.Player.PlayerList
  alias Valimc.World.GameRules

  @doc "Tell the owner a `death` names (`Mob.death`'s `mourner`), if it does."
  def tell(%{mourner: %{owner: owner} = mourner, type: type}) do
    with true <- GameRules.get(:show_death_messages),
         {pid, _} <- PlayerList.find(owner) do
      message = message(type, mourner)
      message = if is_struct(message), do: message, else: Valimc.Text.encode(message)
      PlayerList.deliver(pid, {:chat, message})
    else
      _ -> :ok
    end
  end

  def tell(_death), do: :ok

  @doc "`CombatTracker.getDeathMessage` of a dead mob."
  def message(type, %{name: name, source: source, killer: killer}) do
    victim = name || described(type)
    source = source || :generic_kill

    case killer && (killer.name || killer_name(killer)) do
      nil -> DamageSource.message(source, [victim])
      name -> DamageSource.killer_message(victim, source, name, killer.weapon)
    end
  end

  defp killer_name(%{player: true, uuid: uuid}) do
    case PlayerList.find(uuid) do
      nil -> nil
      {_, %{name: name}} -> {:string, name}
    end
  end

  defp killer_name(%{type: type}), do: described(type)

  defp described(type) do
    case Valimc.Data.EntityTypes.fetch(type) do
      %{description: name} -> {:compound, %{"translate" => {:string, name}}}
      _ -> nil
    end
  end
end
