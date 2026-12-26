defmodule Valimc.Player.Advancements.Packs do
  @moduledoc """
  The advancements of the world's data packs (VMC-053r3), beside vanilla's in
  `Valimc.Player.Advancements.Facts`: `read/1` turns their files into the same
  shape and `publish/2` puts them where every player's checks find them.

  An advancement is taken whole or not at all. One whose criteria ask what no
  event here tells is left out with its reason, so that none is given or missed
  by mistake. A client is told of none of them: they are for what they run. A
  world without any pays one lookup of a term that is not there.
  """
  alias Valimc.Player.Advancements.{Facts, Predicate}
  alias Valimc.Text
  alias Valimc.Text.Identifier

  @key __MODULE__
  @none %{advancements: %{}, children: %{}, listeners: %{}, reward: nil}

  # Whose events tell all that `known?/2` lets a criterion ask.
  @triggers ~w(bee_nest_destroyed bred_animals brewed_potion changed_dimension consume_item cured_zombie_villager
    effects_changed enchanted_item entity_hurt_player entity_killed_player fall_from_height
    filled_bucket fishing_rod_hooked hero_of_the_village impossible inventory_changed item_used_on_block levitation
    location placed_block player_hurt_entity player_interacted_with_entity player_killed_entity
    recipe_crafted recipe_unlocked shot_crossbow slept_in_bed slide_down_block tame_animal tick used_totem
    villager_trade)

  # ## What is published

  @doc "The advancement `id` of a pack, or nil."
  def get(id), do: Map.get(published().advancements, id)

  def ids, do: Map.keys(published().advancements)
  def children(id), do: Map.get(published().children, id, [])

  @doc "The criteria of `trigger`, as `Valimc.Player.Advancements.Facts.listeners/1`."
  def listeners(trigger), do: Map.get(published().listeners, trigger, [])

  defp published, do: :persistent_term.get(@key, @none)

  @doc """
  Gives what an advancement rewards by `commands`, its loot and its function: the
  function named to `publish/2` runs them for the player of the session `state`.
  """
  def reward(state, commands) do
    with fun when fun != nil <- published().reward, do: fun.(state, commands)
    :ok
  end

  @doc """
  Publishes the advancements of `read/1` instead of those before. `reward` is
  the function of a session's state and commands that runs these.
  """
  def publish(advancements, reward) do
    children =
      for({id, %{parent: parent}} <- advancements, parent != nil, do: {parent, id})
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    listeners =
      for({_, %{listeners: listeners}} <- advancements, listener <- listeners, do: listener)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    next =
      if advancements == %{},
        do: @none,
        else: %{
          advancements: advancements,
          children: children,
          listeners: listeners,
          reward: reward
        }

    if next != published(), do: :persistent_term.put(@key, next)
    :ok
  end

  # ## Reading

  @doc """
  The advancements in `files`, `%{id => JSON}`: `{advancements, refused}`, those
  by id and `[{id, reason}]`.
  """
  def read(files) do
    {read, refused} =
      Enum.reduce(files, {%{}, []}, fn {id, bytes}, {read, refused} ->
        case advancement(id, bytes) do
          {:ok, advancement} -> {Map.put(read, id, advancement), refused}
          {:error, reason} -> {read, [{id, reason} | refused]}
        end
      end)

    {Map.new(read, fn {id, advancement} -> {id, rooted(advancement, read)} end),
     Enum.sort(refused)}
  end

  defp advancement(id, bytes) do
    with true <- Facts.vanilla(id) == nil || {:refused, "vanilla's own stays"},
         {:ok, %{} = file} <- JSON.decode(bytes) do
      {:ok, read(id, file)}
    else
      {:refused, reason} -> {:error, reason}
      _ -> {:error, "it is not a JSON object"}
    end
  rescue
    # A field of another kind than it should be.
    _ -> {:error, "it is not right"}
  catch
    {:refused, reason} -> {:error, reason}
  end

  defp read(id, file) do
    criteria = file["criteria"]

    if not is_map(criteria) or criteria == %{},
      do: refuse!("it has no criteria")

    names = Map.keys(criteria)
    requirements = Map.get(file, "requirements", Enum.map(names, &[&1]))

    if not (is_list(requirements) and Enum.all?(requirements, &is_list/1) and
              requirements |> Enum.concat() |> Enum.uniq() |> Enum.sort() == Enum.sort(names)),
       do: refuse!("its requirements do not match its criteria")

    rewards = Map.get(file, "rewards", %{})

    %{
      id: id,
      parent: file["parent"] && id!(file["parent"]),
      root: id,
      group: group(id),
      criteria: names,
      requirements: requirements,
      experience: experience!(rewards),
      recipes: recipes!(rewards),
      commands: commands!(rewards),
      type: nil,
      announce: false,
      hidden: false,
      name: Text.literal(id),
      entry: nil,
      listeners: Enum.map(criteria, &listener(id, &1))
    }
  end

  @doc "What the progress in a pack's advancement `id` is kept under, there or gone."
  def group(id), do: "packs/" <> hd(String.split(id, ":", parts: 2))

  defp experience!(rewards) do
    case Map.get(rewards, "experience", 0) do
      points when is_integer(points) -> points
      _ -> refuse!("its experience is not a whole number")
    end
  end

  defp recipes!(rewards) do
    case Map.get(rewards, "recipes", []) do
      names when is_list(names) -> Enum.map(names, &id!/1)
      _ -> refuse!("its recipes are not a list")
    end
  end

  # `AdvancementRewards.grant`: the loot first, then the function.
  defp commands!(rewards) do
    tables = rewards |> Map.get("loot", []) |> List.wrap() |> Enum.map(&id!/1)
    function = rewards["function"]

    Enum.map(tables, &"loot give @s loot #{&1}") ++
      if(function, do: ["function #{id!(function)}"], else: [])
  end

  defp id!(name) when is_binary(name) do
    case Identifier.parse(name) do
      {:ok, id} -> id
      _ -> refuse!("#{name} is not an ID")
    end
  end

  defp id!(_other), do: refuse!("an ID is missing")
  defp refuse!(reason), do: throw({:refused, reason})

  # A parent that is not there, or below itself, is none.
  defp rooted(%{parent: parent} = advancement, read) do
    case root(parent, read, [advancement.id]) do
      nil -> %{advancement | parent: nil}
      root -> %{advancement | root: root}
    end
  end

  defp root(nil, _read, _below), do: nil

  defp root(id, read, below) do
    cond do
      id in below -> nil
      vanilla = Facts.vanilla(id) -> vanilla.root
      is_map_key(read, id) and read[id].parent == nil -> id
      is_map_key(read, id) -> root(read[id].parent, read, [id | below])
      true -> nil
    end
  end

  # ---- Criteria ----

  defp listener(id, {name, %{"trigger" => trigger} = criterion}) when is_binary(trigger) do
    trigger = String.replace_prefix(trigger, "minecraft:", "")

    if trigger not in @triggers, do: refuse!("the trigger #{trigger} is not supported")

    tests =
      try do
        Predicate.compile(trigger, criterion["conditions"] || %{})
      rescue
        _ -> refuse!("the criterion #{name} asks what is not supported")
      end

    for {key, test} <- tests,
        not known?(subject(trigger, key), test),
        do: refuse!("the criterion #{name} asks of #{key} what is not supported")

    {Map.fetch!(Predicate.triggers(), trigger), {id, name, tests}}
  end

  defp listener(_id, {name, _}), do: refuse!("the criterion #{name} has no trigger")

  # Whom a condition asks about decides what the event knows of it.
  defp subject(_trigger, :player), do: :player
  defp subject("bred_animals", _), do: :kind
  defp subject("player_killed_entity", :entity), do: :dead
  defp subject("player_killed_entity", _), do: :unknown
  defp subject("effects_changed", :source), do: :unknown

  defp subject(trigger, :location) when trigger in ["placed_block", "item_used_on_block"],
    do: :block

  defp subject(_trigger, :entity), do: :mob
  defp subject(_trigger, _key), do: :value

  defp known?(:unknown, _test), do: false

  defp known?(subject, {kind, tests}) when kind in [:all, :any],
    do: Enum.all?(tests, &known?(subject, &1))

  defp known?(subject, {:not, test}), do: known?(subject, test)

  defp known?(:block, {:tool, _}), do: true
  defp known?(:block, {:block, _, _}), do: true

  defp known?(:block, {:at, _, {:location, tests}}),
    do: Enum.all?(tests, &(match?({:smokey, _}, &1) or place?(&1, [])))

  defp known?(:block, _test), do: false

  defp known?(:value, {:damage, tests}), do: Enum.all?(tests, &damage?/1)
  defp known?(:value, {:location, tests}), do: Enum.all?(tests, &place?(&1, []))
  defp known?(:value, {:entity, _}), do: false
  defp known?(:value, _test), do: true

  defp known?(subject, {:entity, tests}), do: Enum.all?(tests, &entity?(subject, &1))
  defp known?(_subject, _test), do: false

  defp entity?(_subject, {:type, _}), do: true
  defp entity?(:kind, _test), do: false
  defp entity?(_subject, {:distance, _}), do: true
  defp entity?(_subject, {:baby, _}), do: true

  defp entity?(:player, {:where, {:location, tests}}),
    do: Enum.all?(tests, &place?(&1, Facts.structures()))

  defp entity?(_subject, {:where, {:location, tests}}), do: Enum.all?(tests, &place?(&1, []))
  defp entity?(:player, {:stepping_on, {:location, tests}}), do: Enum.all?(tests, &place?(&1, []))
  defp entity?(subject, {:equipment, _}), do: subject in [:player, :mob]
  defp entity?(:player, {:vehicle, {:entity, tests}}), do: Enum.all?(tests, &entity?(:kind, &1))
  defp entity?(_subject, _test), do: false

  defp damage?({:source, {:source, tests}}) do
    Enum.all?(tests, fn
      {:tagged, _, _} -> true
      {:direct, {:entity, tests}} -> Enum.all?(tests, &match?({:type, _}, &1))
    end)
  end

  defp damage?(_test), do: true

  # A chunk keeps the starts of the structures vanilla's advancements ask for.
  defp place?({:structure, names}, structures), do: Enum.all?(names, &(&1 in structures))
  defp place?({:smokey, _}, _structures), do: false
  defp place?(_test, _structures), do: true
end
