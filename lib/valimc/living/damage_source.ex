defmodule Valimc.Living.DamageSource do
  @moduledoc """
  A damage source (vanilla `DamageSource`): its damage type, decided by the
  generated `damage_type` registry and tags (`Valimc.Protocol.DamageTypes`),
  and the entities that caused it once combat exists. Rules ask its tags
  (`bypasses_armor`, `is_fire`, ...) rather than listing types; the food
  exhaustion, difficulty scaling and death message come from the type's facts.
  """
  alias Valimc.Data.EntityTypes
  alias Valimc.Protocol.DamageTypes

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

  @doc "Whether the source's damage type is in the tag of the whole name `tag`; false for one there is not."
  def in_tag?(source, tag), do: tag in DamageTypes.tags(type(source))

  @doc "Whether an entity of `type` never feels it: fire or a fall it is immune to (`isInvulnerableToBase`)."
  def unfelt?(source, type) do
    (is?(source, :is_fire) and EntityTypes.fetch(type).fire_immune) or
      (is?(source, :is_fall) and EntityTypes.tag?(type, "fall_damage_immune"))
  end

  @doc "Whether it lights a TNT minecart (`MinecartTNT.damageSourceIgnitesTnt`), of what is no projectile."
  def ignites?(source), do: is?(source, :is_fire) or is?(source, :is_explosion)

  @doc "The registry name of the source's damage type (`minecraft:fall`)."
  def name(source), do: DamageTypes.name(type(source))

  def id(source), do: DamageTypes.id(type(source))

  @doc "Armor applies (and wears) unless the type bypasses it."
  def wears_armor?(source), do: not is?(source, :bypasses_armor)

  @doc "What a player hurt by this type sounds like (`Player.getHurtSound`)."
  def hurt_sound(source), do: DamageTypes.fact(type(source)).sound

  @doc "Food exhaustion a player takes from a hit of this type."
  def exhaustion(source), do: DamageTypes.fact(type(source)).exhaustion

  @doc """
  Whether a player's damage of this source scales with the difficulty
  (`DamageSource.scalesWithDifficulty`): always, or when a living entity
  that is not a player caused it (`living_non_player`).
  """
  def scales_with_difficulty?(source, living_non_player \\ false) do
    case DamageTypes.fact(type(source)).scaling do
      :always -> true
      :never -> false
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
    id = message_id(source)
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
  def message_id(source), do: DamageTypes.fact(type(source)).message_id

  @doc "What kind of death message the type has (`DeathMessageType`)."
  def death_message_kind(source), do: DamageTypes.fact(type(source)).death_message

  @doc "`death.attack.<id>` of `source` with `names` (text tags): the victim, then its killer."
  def message(source, names) do
    id = message_id(source)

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

  def death_message(name, %__MODULE__{type: type}), do: death_message(name, type)

  def death_message(name, :self_magic),
    do: translated("death.attack.indirectMagic", [text(name), text(name)])

  def death_message(name, type) when is_atom(type) do
    key = "death.attack." <> message_id(type)

    if death_message_kind(type) == :intentional_game_design,
      do: designed(name, key),
      else: translated(key, [text(name)])
  end

  # The message of a bed or anchor (VMC-040a) and a bracketed link to the bug it answers.
  defp designed(name, key) do
    {:compound, link} = translated("chat.square_brackets", [translated(key <> ".link", nil)])

    link =
      Map.merge(link, %{
        "click_event" =>
          {:compound,
           %{
             "action" => {:string, "open_url"},
             "url" => {:string, "https://bugs.mojang.com/browse/MCPE-28723"}
           }},
        "hover_event" =>
          {:compound, %{"action" => {:string, "show_text"}, "value" => {:string, "MCPE-28723"}}}
      })

    # Its events are server text (item text refuses them).
    %Valimc.Protocol.ServerText{
      tag: translated(key <> ".message", [text(name), {:compound, link}])
    }
  end

  defp translated(key, nil), do: {:compound, %{"translate" => {:string, key}}}

  defp translated(key, args),
    do: {:compound, %{"translate" => {:string, key}, "with" => Valimc.Data.NBT.list(args)}}

  defp text(name) when is_binary(name), do: {:string, name}
  defp text(tag), do: tag
end
