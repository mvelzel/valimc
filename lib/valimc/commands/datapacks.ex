defmodule Valimc.Commands.Datapacks do
  @moduledoc """
  The world's data packs as `/datapack` and `/reload` see them
  (`PackRepository`, `MinecraftServer.reloadResources`, VMC-053r1): which are
  there, which are chosen and in what order, and what they give. Registries are read
  before anything else starts (`tags_at_start!/1`), and stay as they are.

  This owner reads the packs at the start and at each reload and publishes
  what is in them (`Valimc.Commands.Functions.publish/2`); nothing asks it to
  run a command. The choice is kept with the world
  (`Valimc.Storage.DataPack.choose/2`). A pack that is not in it is new and is
  chosen by itself.

  Of vanilla's own packs `vanilla` is always chosen; the feature packs
  (`minecart_improvements` and the like) need a world made for them, which
  ValiMC does not make. What a pack changes in the world's generation is not
  chosen here (`Valimc.Worldgen.Datapacks`), though the tags of biomes, features
  and structures that the running game asks for are the packs'.
  """
  use GenServer
  require Logger
  alias Valimc.Blocks.{CookingRecipes, Loot}
  alias Valimc.Commands.{Functions, GameLoop, LootData, Source}
  alias Valimc.Commands.Functions.Reader
  alias Valimc.Data.Tags
  alias Valimc.Menus.Recipes
  alias Valimc.Player.Advancements.Packs, as: Advancements
  alias Valimc.Player.PlayerList
  alias Valimc.Storage.{DataPack, PackRegistries, PackTags}
  alias Valimc.Text
  alias Valimc.World.TagSwap

  @reward_ms 60_000
  @features ~w(minecart_improvements redstone_experiments trade_rebalance)
  @built_in for(
              name <- ["vanilla" | @features],
              do: %DataPack{
                id: name,
                name: name,
                features: if(name in @features, do: ["minecraft:" <> name], else: [])
              }
            )

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The packs there are, by ID, and the IDs chosen, the lowest first: `{available, selected}`."
  def packs(server \\ __MODULE__), do: GenServer.call(server, :packs, :infinity)

  @doc "As `packs/1`, after looking in the folder again."
  def rescan(server \\ __MODULE__), do: GenServer.call(server, :rescan, :infinity)

  @doc "Chooses packs and reads all of them again."
  def select(ids, server \\ __MODULE__), do: GenServer.call(server, {:select, ids}, :infinity)

  @doc "Reads the chosen packs and those that are new."
  def reload(server \\ __MODULE__), do: GenServer.call(server, :reload, :infinity)

  @doc "Where the packs are, or nil without a world folder."
  def base(server \\ __MODULE__), do: GenServer.call(server, :base, :infinity)

  # `PackLocationInfo`: one of vanilla's own has its name and text in the client.
  def built_in?(%DataPack{path: path}), do: path == nil

  def title(%{path: nil, name: name}), do: Text.translatable("dataPack.#{name}.name")
  def title(%{name: name}), do: Text.literal(name)

  def description(%{path: nil, name: name}),
    do: Text.translatable("dataPack.#{name}.description")

  def description(pack), do: pack.description

  @impl true
  def init(opts) do
    state = begin(Keyword.get(opts, :dir, Valimc.config(:world_path)))
    {:ok, load(%{state | selected: state.selected ++ found(state)})}
  end

  @doc """
  The tags and registries of the world at `base`, for its start: what else is made at
  the start is made of them, and `/reload` leaves the registries
  (`Valimc.Storage.PackRegistries`).
  """
  def tags_at_start!(base) do
    state = begin(base)
    packs = chosen(state, state.selected ++ unknown(state))
    PackRegistries.load!(packs, &LootData.Requirements.check/2)
  end

  defp begin(base) do
    {enabled, disabled} = choice(base)
    state = look(%{base: base, available: %{}, selected: enabled, disabled: disabled, tags: %{}})

    if "vanilla" in state.selected,
      do: state,
      else: %{state | selected: ["vanilla" | state.selected]}
  end

  # A world that never chose starts with `initial-enabled-packs` and without
  # `initial-disabled-packs`.
  defp choice(base) do
    case DataPack.choice!(base) do
      {[], []} ->
        {Valimc.config(:initial_enabled_packs), Valimc.config(:initial_disabled_packs)}

      choice ->
        choice
    end
  end

  @impl true
  def handle_call(:packs, _from, state), do: {:reply, view(state), state}
  def handle_call(:base, _from, state), do: {:reply, state.base, state}

  def handle_call(:rescan, _from, state) do
    state = look(state)
    {:reply, view(state), state}
  end

  def handle_call({:select, ids}, _from, state),
    do: {:reply, :ok, load(%{look(state) | selected: ids})}

  def handle_call(:reload, _from, state) do
    state = look(state)
    {:reply, :ok, load(%{state | selected: state.selected ++ found(state)})}
  end

  @impl true
  def handle_info(:retire_facts, state) do
    if TagSwap.retire() > 0, do: TagSwap.retire_later(self())
    {:noreply, state}
  end

  defp view(state), do: {state.available, state.selected}

  defp look(state) do
    available = Map.new(@built_in ++ DataPack.discover(state.base), &{&1.id, &1})
    {there, gone} = Enum.split_with(state.selected, &is_map_key(available, &1))
    for id <- gone, do: Logger.warning("Missing data pack #{id}")
    %{state | available: available, selected: there}
  end

  # New packs, which are chosen by themselves unless they need a feature.
  defp found(state) do
    found = unknown(state)
    for id <- found, do: Logger.info("Found the new data pack #{id}, loading it")
    found
  end

  defp unknown(state) do
    for {id, pack} <- Enum.sort(state.available),
        id not in state.selected and id not in state.disabled,
        pack.features == [],
        do: id
  end

  defp chosen(state, ids), do: for(id <- ids, pack = state.available[id], do: pack)

  # A pack that was not chosen when the packs were read is a disabled one.
  defp load(state) do
    chosen = chosen(state, state.selected)
    selected = Enum.map(chosen, & &1.id)
    disabled = Map.keys(state.available) -- selected

    state = %{state | selected: selected, disabled: disabled}
    write_choice(state)

    # What a pack names is asked of the tags that come with it.
    tags = PackTags.load(chosen, state.tags, Map.get(Tags.in_force(), :registries, %{}))
    Tags.reading(tags, fn -> publish(chosen, tags) end)
    GameLoop.reloaded()
    %{state | tags: tags}
  end

  # Everything is read beside the running game. The tags, the rules made of them,
  # the recipes and the loot then change in one step between two ticks of every
  # group (`Valimc.World.TagSwap`), and players are told in vanilla's order
  # (`PlayerList.reloadResources`).
  defp publish(chosen, tags) do
    {recipes, bad} = recipes(chosen)
    refused("recipe", bad)
    # A loot table smelts as the recipes say.
    {use_loot, bad} = loot(chosen, tags, CookingRecipes.smelting(recipes))
    refused("loot table", bad)
    changed = TagSwap.prepare(tags)

    TagSwap.commit(changed, fn ->
      :ok = Recipes.use_table(recipes)
      :ok = use_loot.()
    end)

    # Functions hold what these name.
    functions = functions(chosen, tags)
    :ok = Functions.publish(functions, tags(chosen, functions))
    advancements(chosen)

    if changed do
      kept(tags)
      TagSwap.retire_later(self())
      PlayerList.broadcast({:tags_reloaded})
    end

    PlayerList.broadcast({:recipes_reloaded})
  end

  # The simulation knows water and lava, not their tags.
  defp kept(tags) do
    vanilla = Tags.sets(Tags.vanilla(), "fluid", & &1)
    now = Tags.sets(tags, "fluid", & &1)

    for tag <- ["minecraft:water", "minecraft:lava"], now[tag] != vanilla[tag] do
      Logger.warning(
        "Data packs change the fluid tag ##{tag}: commands, predicates and clients follow, " <>
          "what flows, burns and drowns stays vanilla's"
      )
    end

    :ok
  end

  # Only once there is something to say: most worlds have no packs.
  defp write_choice(%{base: nil}), do: :ok

  defp write_choice(state) do
    choice = {state.selected, state.disabled}
    plain? = choice == {["vanilla"], Enum.sort(@features)}

    if choice != DataPack.choice!(state.base) and
         not (plain? and DataPack.choice!(state.base) == {[], []}),
       do: :ok = DataPack.choose(state.base, choice)

    :ok
  end

  # ## What the packs hold

  defp refused(kind, files) do
    for {id, reason} <- files, do: Logger.warning("The #{kind} #{id} cannot be used: #{reason}")
    :ok
  end

  # What loot tables name comes first, and then the tables, which Rust or
  # `Valimc.Commands.LootData` runs: `{commit, refused}`.
  defp loot(packs, tags, smelting) do
    given =
      Map.new(LootData.directories(), fn {kind, directory} ->
        {kind,
         {DataPack.highest(packs, directory, ".json"),
          DataPack.sourced(packs, "tags/" <> directory, ".json")}}
      end)

    {data, refused} = LootData.prepare(given)
    elsewhere = {LootData.given(data), &LootData.tables(&1, data), &LootData.Play.run/2}
    {files, _} = given.table
    {use_tables, tables} = Loot.prepare(files, elsewhere, tags, smelting)

    for {kind, id, reason} <- refused, kind != :table do
      Logger.warning("The #{LootData.name(kind)} #{id} cannot be used: #{reason}")
    end

    # Which of the two reasons says more is the one of what reads them all.
    reasons = for {:table, id, reason} <- refused, into: %{}, do: {id, reason}

    commit = fn ->
      :ok = LootData.use_data(data)
      use_tables.()
    end

    {commit, for({id, reason} <- tables, do: {id, Map.get(reasons, id, reason)})}
  end

  defp advancements(packs) do
    {read, refused} = packs |> DataPack.highest("advancement", ".json") |> Advancements.read()

    refused("advancement", refused)
    :ok = Advancements.publish(read, &reward/2)
  end

  @doc """
  Runs an advancement's reward `commands` as the player of the session `state`
  (`AdvancementRewards.grant`): with a gamemaster's level, in silence, in a
  process of its own, so that the group the player is in goes on.
  """
  def reward(state, commands) do
    source = %{Source.player(state) | level: Functions.level(), silent: true}

    started =
      Task.Supervisor.start_child(Valimc.CommandWorkers, fn ->
        {:ok, timer} = :timer.kill_after(@reward_ms)
        Enum.each(commands, &Valimc.Commands.run(source, &1))
        :timer.cancel(timer)
      end)

    with {:error, reason} <- started,
         do: Logger.error("An advancement's reward was not given: #{inspect(reason)}")

    :ok
  end

  defp functions(packs, tags) do
    level = Functions.level()

    packs
    |> DataPack.highest("function", ".mcfunction")
    |> Task.async_stream(
      fn {id, bytes} ->
        {id, Tags.reading(tags, fn -> Reader.read(id, bytes, level) end)}
      end,
      ordered: false,
      timeout: :infinity
    )
    |> Enum.reduce(%{}, fn
      {:ok, {id, {:ok, function}}}, functions ->
        Map.put(functions, id, function)

      {:ok, {id, {:error, reason}}}, functions ->
        Logger.error("Failed to load function #{id}: #{reason}")
        functions
    end)
  end

  @doc false
  def tags(packs, functions) do
    packs
    |> DataPack.sourced("tags/function", ".json")
    |> PackTags.build("tags/function", &if(is_map_key(functions, &1), do: &1))
  end

  @doc """
  The recipes of `packs`, vanilla's among them, under the tags in force:
  `{table, refused}` (`Recipes.build/2`), or vanilla's own table.
  """
  def recipes(packs) do
    vanilla = Map.new(Recipes.names(), &{&1, :vanilla})
    files = DataPack.highest(packs, "recipe", ".json", vanilla)
    tags = Tags.current()

    if files == vanilla and tags == Tags.vanilla(),
      do: {Recipes.vanilla(), []},
      else: Recipes.build(files, tags["minecraft:item"])
  end
end
