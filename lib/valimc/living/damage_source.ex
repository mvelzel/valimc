defmodule Valimc.Living.DamageSource do
  @moduledoc """
  A damage source (vanilla `DamageSource`): its damage type, decided by the
  generated `damage_type` registry and tags (`Valimc.Protocol.DamageTypes`),
  and the entities that caused it once combat exists. Rules ask its tags
  (`bypasses_armor`, `is_fire`, ...) rather than listing types; the food
  exhaustion, difficulty scaling and death message keys come from the pinned
  facts (`DamageMessageOracle`).
  """
  use Valimc.Data.Facts, "protocol/damage_messages.json"
  alias Valimc.Protocol.DamageTypes
  @messages @facts["keys"]
  @types @facts["types"]
  unless map_size(@messages) > 0 and Map.keys(@types) == Map.keys(@messages),
    do: raise("Wrong native death message keys")

  use Valimc.Data.Facts, file: "registry/combat_facts.json", as: :combat
  # Every damage type's death message id and difficulty scaling (VMC-037n).
  @combat_types Map.new(@combat["damage_types"], fn {"minecraft:" <> type, row} ->
                  {String.to_atom(type), {row["message_id"], String.to_atom(row["scaling"])}}
                end)

  @sounds Map.new(@combat["damage_types"], fn {"minecraft:" <> type, row} ->
            {String.to_atom(type), row["sound"]}
          end)

  defstruct [:type, causing: nil, direct: nil]

  @doc "A source of damage type `type` (an atom such as `:in_fire`); an unknown type raises."
  def new(%__MODULE__{} = source), do: source

  def new(type) when is_atom(type) do
    DamageTypes.id(type)
    %__MODULE__{type: type}
  end

  def type(%__MODULE__{type: type}), do: type
  def type(type) when is_atom(type), do: type

  def known?(%__MODULE__{type: type}), do: DamageTypes.known?(type)
  def known?(type) when is_atom(type), do: DamageTypes.known?(type)
  def known?(_), do: false

  @doc "Whether the source's damage type has tag `tag` (an unknown tag raises)."
  def is?(source, tag), do: DamageTypes.tag?(type(source), tag)

  def id(source), do: DamageTypes.id(type(source))

  @doc "Armor applies (and wears) unless the type bypasses it."
  def wears_armor?(source), do: not is?(source, :bypasses_armor)

  @doc "What a player hurt by this type sounds like (`Player.getHurtSound`)."
  def hurt_sound(source), do: Map.fetch!(@sounds, type(source))

  @doc "Food exhaustion a player takes from a hit of this type."
  # A bed's or anchor's explosion (VMC-040a) takes the explosion's 0.1F
  # (`SleepOracle` checks it).
  def exhaustion(source) do
    case type(source) do
      :bad_respawn_point -> 0.10000000149011612
      type -> get_in(@types, [Atom.to_string(type), "exhaustion"]) || 0.0
    end
  end

  @doc """
  Whether a player's damage of this source scales with the difficulty
  (`DamageSource.scalesWithDifficulty`): always, or when a living entity
  that is not a player caused it (`living_non_player`).
  """
  def scales_with_difficulty?(source, living_non_player \\ false) do
    # No pinned damage type has vanilla's third scaling, `never`.
    case elem(Map.fetch!(@combat_types, type(source)), 1) do
      :always -> true
      :when_caused_by_living_non_player -> living_non_player
    end
  end

  @doc """
  `getLocalizedDeathMessage` of a hit an entity caused: `death.attack.<id>`
  naming the victim `name` (text or a plain name) and the killer's display
  name `killer` (a text tag), and the `weapon` in its main hand when that has
  a custom name.
  """
  def killer_message(name, source, killer, weapon \\ nil) do
    {id, _} = Map.fetch!(@combat_types, type(source))
    victim = text(name)

    case Valimc.Protocol.ItemData.named_display(weapon) do
      nil ->
        message(source, [victim, killer])

      display ->
        # An item's hover is server text.
        %Valimc.Protocol.ServerText{
          tag:
            {:compound,
             %{
               "translate" => {:string, "death.attack." <> id <> ".item"},
               "with" => Valimc.Data.NBT.list([victim, killer, display])
             }}
        }
    end
  end

  @doc "The damage type's message id (`DamageType.msgId`)."
  def message_id(source), do: elem(Map.fetch!(@combat_types, type(source)), 0)

  @doc "`death.attack.<id>` of `source` with `names` (text tags): the victim, then its killer."
  def message(source, names) do
    {id, _} = Map.fetch!(@combat_types, type(source))

    {:compound,
     %{
       "translate" => {:string, "death.attack." <> id},
       "with" => Valimc.Data.NBT.list(names)
     }}
  end

  @doc """
  Death message text naming `name` (text or a plain name): environmental, or
  self magic naming the held item.
  """
  def death_message(name, {:self_magic, held}) do
    plain = death_message(name, :self_magic)

    case Valimc.Protocol.ItemData.named_display(held) do
      nil ->
        plain

      display ->
        %Valimc.Protocol.ServerText{
          tag:
            {:compound,
             %{
               "translate" => {:string, "death.attack.indirectMagic.item"},
               "with" => Valimc.Data.NBT.list([text(name), text(name), display])
             }}
        }
    end
  end

  # `DeathMessageType.INTENTIONAL_GAME_DESIGN` (a bed or anchor, VMC-040a):
  # the message and a bracketed link to the bug it answers.
  def death_message(name, :bad_respawn_point) do
    link =
      {:compound,
       %{
         "translate" => {:string, "chat.square_brackets"},
         "with" =>
           Valimc.Data.NBT.list([
             {:compound, %{"translate" => {:string, "death.attack.badRespawnPoint.link"}}}
           ]),
         "click_event" =>
           {:compound,
            %{
              "action" => {:string, "open_url"},
              "url" => {:string, "https://bugs.mojang.com/browse/MCPE-28723"}
            }},
         "hover_event" =>
           {:compound, %{"action" => {:string, "show_text"}, "value" => {:string, "MCPE-28723"}}}
       }}

    # Its events are server text (item text refuses them).
    %Valimc.Protocol.ServerText{
      tag:
        {:compound,
         %{
           "translate" => {:string, "death.attack.badRespawnPoint.message"},
           "with" => Valimc.Data.NBT.list([text(name), link])
         }}
    }
  end

  def death_message(name, %__MODULE__{type: type}), do: death_message(name, type)

  def death_message(name, source) when is_atom(source) do
    {key, names} =
      if source == :self_magic,
        do: {"death.attack.indirectMagic", [name, name]},
        else: {Map.fetch!(@messages, Atom.to_string(source)), [name]}

    {:compound,
     %{
       "translate" => {:string, key},
       "with" => Valimc.Data.NBT.list(Enum.map(names, &text/1))
     }}
  end

  defp text(name) when is_binary(name), do: {:string, name}
  defp text(tag), do: tag
end
