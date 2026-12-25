defmodule Valimc.Entity.Tags do
  @moduledoc """
  Scoreboard tags (`Entity.tags`, VMC-053q1) and the SNBT they are kept in:
  what an entity holds that no modelled field does (`preserved`), one text of
  a compound by vanilla's names.
  """
  alias Valimc.Data.NBT
  alias Valimc.Living.DamageSource
  alias Valimc.Text.{Reader, Snbt}

  @maximum 1024

  @doc "The fields of the kept text `snbt` (nil: none)."
  def fields(nil), do: %{}

  def fields(snbt) when is_binary(snbt) do
    {{:compound, fields}, _} = Snbt.parse_compound(Reader.new(snbt))
    fields
  end

  @doc "Whether the kept text `snbt` sets `flag` (`Silent`, `Glowing`, ...)."
  def flag?(nil, _flag), do: false

  def flag?(snbt, flag) do
    String.contains?(snbt, flag) and
      match?({_, n} when is_integer(n) and n != 0, fields(snbt)[flag])
  end

  @doc "Whether the kept text `snbt` makes it `Invulnerable` (`isPermanentlyInvulnerable`)."
  def invulnerable?(snbt), do: flag?(snbt, "Invulnerable")

  @doc """
  Whether that keeps a hit of `source` (`DamageSource`) by `attacker` (or nil)
  from it (`isInvulnerableToBase`): not the void or `/kill`, nor a creative
  player's.
  """
  def spared?(snbt, source, attacker),
    do:
      invulnerable?(snbt) and not DamageSource.is?(source, :bypasses_invulnerability) and
        attacker[:creative] != true

  @doc "The name the kept text `snbt` gives (`CustomName`), nil for none."
  def name(snbt) do
    name = fields(snbt)["CustomName"]
    if name != nil and match?({:ok, _}, Valimc.Text.Codec.decode(name)), do: name
  end

  @doc "`fields` as kept text, nil for none."
  def text(fields) when fields == %{}, do: nil
  def text(fields), do: Snbt.to_string({:compound, fields})

  @doc """
  A mob's `death` with the loot table its kept text `snbt` names instead of
  its type's (`DeathLootTable`, VMC-097d), and that one's seed (0: none).
  """
  def own_loot(death, snbt) do
    with true <- is_binary(snbt) and String.contains?(snbt, "DeathLootTable"),
         fields = fields(snbt),
         {:string, table} <- fields["DeathLootTable"] do
      table = if String.contains?(table, ":"), do: table, else: "minecraft:" <> table

      seed =
        case fields["DeathLootTableSeed"] do
          {kind, seed} when kind in [:byte, :short, :int, :long] -> seed
          _ -> 0
        end

      Map.merge(death, %{loot_table: table, loot_seed: seed})
    else
      _ -> death
    end
  end

  @doc "The scoreboard tags in the kept text `snbt`."
  def read(nil), do: []
  def read(snbt), do: if(String.contains?(snbt, "Tags"), do: of(fields(snbt)), else: [])

  @doc "The tags `fields` name (`Tags`)."
  def of(%{"Tags" => {:list, _} = list}), do: for({:string, tag} <- NBT.items(list), do: tag)
  def of(_fields), do: []

  @doc "`fields` with `tags`."
  def put(fields, []), do: Map.delete(fields, "Tags")
  def put(fields, tags), do: Map.put(fields, "Tags", NBT.list(Enum.map(tags, &{:string, &1})))

  @doc "`tags` with `tag` added (`Entity.addTag`: at most 1,024), or nil unchanged."
  def add(tags, tag), do: if(tag not in tags and length(tags) < @maximum, do: tags ++ [tag])

  @doc "`tags` without `tag`, or nil unchanged."
  def remove(tags, tag), do: if(tag in tags, do: List.delete(tags, tag))
end
