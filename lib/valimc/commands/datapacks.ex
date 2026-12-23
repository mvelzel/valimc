defmodule Valimc.Commands.Datapacks do
  @moduledoc """
  The world's data packs as `/datapack` and `/reload` see them
  (`PackRepository`, `MinecraftServer.reloadResources`, VMC-053r1): which are
  there, which are chosen and in what order, and the functions they give.

  This owner reads the packs at the start and at each reload and publishes
  what is in them (`Valimc.Commands.Functions.publish/2`); nothing asks it to
  run a command. The choice is kept with the world
  (`Valimc.Storage.DataPack.choose/2`). A pack that is not in it is new and is
  chosen by itself.

  Of vanilla's own packs `vanilla` is always chosen; the feature packs
  (`minecart_improvements` and the like) need a world made for them, which
  ValiMC does not make. What a pack changes in the world's generation is not
  chosen here (`Valimc.Worldgen.Datapacks`).
  """
  use GenServer
  require Logger
  alias Valimc.Blocks.Loot
  alias Valimc.Commands.{Functions, GameLoop, Predicates, Source}
  alias Valimc.Commands.Functions.Reader
  alias Valimc.Player.Advancements.Packs, as: Advancements
  alias Valimc.Storage.DataPack
  alias Valimc.Text
  alias Valimc.Text.Identifier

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
    base = Keyword.get(opts, :dir, Valimc.config(:world_path))
    {enabled, disabled} = DataPack.choice!(base)
    state = look(%{base: base, available: %{}, selected: enabled, disabled: disabled})

    state =
      if "vanilla" in state.selected,
        do: state,
        else: %{state | selected: ["vanilla" | state.selected]}

    {:ok, load(%{state | selected: state.selected ++ found(state)})}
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

  defp view(state), do: {state.available, state.selected}

  defp look(state) do
    available = Map.new(@built_in ++ DataPack.discover(state.base), &{&1.id, &1})
    {there, gone} = Enum.split_with(state.selected, &is_map_key(available, &1))
    for id <- gone, do: Logger.warning("Missing data pack #{id}")
    %{state | available: available, selected: there}
  end

  # New packs, which are chosen by themselves unless they need a feature.
  defp found(state) do
    for {id, pack} <- Enum.sort(state.available),
        id not in state.selected and id not in state.disabled,
        pack.features == [] do
      Logger.info("Found the new data pack #{id}, loading it")
      id
    end
  end

  # A pack that was not chosen when the packs were read is a disabled one.
  defp load(state) do
    chosen = for id <- state.selected, pack = state.available[id], pack.path, do: pack
    selected = for id <- state.selected, is_map_key(state.available, id), do: id
    disabled = Map.keys(state.available) -- selected

    state = %{state | selected: selected, disabled: disabled}
    write_choice(state)

    refused("loot table", chosen |> DataPack.highest("loot_table", ".json") |> Loot.publish())
    # Functions hold the predicates they name.
    :ok = Predicates.publish(DataPack.highest(chosen, "predicate", ".json"))
    functions = functions(chosen)
    :ok = Functions.publish(functions, tags(chosen, functions))
    advancements(chosen)
    GameLoop.reloaded()
    state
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

  defp functions(packs) do
    level = Functions.level()

    packs
    |> DataPack.highest("function", ".mcfunction")
    |> Task.async_stream(fn {id, bytes} -> {id, Reader.read(id, bytes, level)} end,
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
  # `TagLoader`: the entries of all packs together, from the last that replaces.
  def tags(packs, functions) do
    entries =
      for {id, stack} <- DataPack.stacks(packs, "tags/function", ".json"), into: %{} do
        {id,
         Enum.reduce(stack, [], fn bytes, entries ->
           case tag_file(bytes) do
             {:ok, true, more} ->
               more

             {:ok, false, more} ->
               entries ++ more

             :error ->
               Logger.error("Couldn't read tag list #{id}")
               entries
           end
         end)}
      end

    entries
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce(%{}, &build(&1, entries, functions, &2))
    |> Map.reject(fn {_id, members} -> members == nil end)
  end

  defp tag_file(bytes) do
    with {:ok, %{"values" => values} = file} when is_list(values) <- JSON.decode(bytes),
         replace when is_boolean(replace) <- Map.get(file, "replace", false),
         entries = Enum.map(values, &tag_entry/1),
         false <- :error in entries do
      {:ok, replace, entries}
    else
      _ -> :error
    end
  end

  defp tag_entry(%{"id" => name} = entry) when is_binary(name) do
    with required when is_boolean(required) <- Map.get(entry, "required", true),
         {named, _} <- tag_entry(name) do
      {named, required}
    else
      _ -> :error
    end
  end

  defp tag_entry("#" <> name), do: entry(:tag, name)
  defp tag_entry(name) when is_binary(name), do: entry(:function, name)
  defp tag_entry(_other), do: :error

  defp entry(kind, name) do
    case Identifier.parse(name) do
      {:ok, id} -> {{kind, id}, true}
      :error -> :error
    end
  end

  # Tags after the tags they hold; nil marks one that is being built or failed,
  # so a circle fails as a reference that is missing.
  defp build(id, entries, _functions, built)
       when is_map_key(built, id) or not is_map_key(entries, id),
       do: built

  defp build(id, entries, functions, built) do
    built =
      for({{:tag, held}, _} <- entries[id], do: held)
      |> Enum.reduce(Map.put(built, id, nil), &build(&1, entries, functions, &2))

    {members, missing} =
      Enum.reduce(entries[id], {[], []}, fn {{kind, held}, required}, {members, missing} ->
        found =
          case kind do
            :function -> if is_map_key(functions, held), do: [held]
            :tag -> built[held]
          end

        cond do
          found != nil -> {members ++ found, missing}
          required -> {members, [held | missing]}
          true -> {members, missing}
        end
      end)

    if missing == [] do
      Map.put(built, id, Enum.uniq(members))
    else
      Logger.error(
        "Couldn't load tag #{id} as it is missing following references: " <>
          Enum.join(Enum.reverse(missing), ", ")
      )

      built
    end
  end
end
