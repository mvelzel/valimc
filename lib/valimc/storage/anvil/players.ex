defmodule Valimc.Storage.Anvil.Players do
  @moduledoc """
  Vanilla's player files (`players/data/UUID.dat`) with the statistics and
  advancements beside them, and ValiMC's player files, for import and export
  (VMC-055c). `Valimc.Player.PlayerTag` maps the fields; the vehicle a player
  left the game in, the parrots on its shoulders and its pearls in flight are entities
  (`Valimc.Storage.Anvil.Entity`).

  One player is in memory at a time. A file that does not read, nor its
  `.dat_old`, is left aside: the import keeps it, names it in its report, and the
  player joins as new. What a file holds that ValiMC does not (its recipe book's
  settings, an item of a data pack) comes back from the kept
  file with the export.
  """
  require Logger

  alias Valimc.Data.{NBT, UUID}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{GameMode, PlayerTag, State, Statistics, Storage}
  alias Valimc.Player.Advancements.Progress
  alias Valimc.Storage.{DataFix, DurableFile}
  alias Valimc.Storage.Anvil.Entity
  alias Valimc.World.{Dimension, Settings}

  @dir "players/data"
  # Of a fight or a blast, over by the time the player is back.
  @moment ~w(last_hurt_by_player last_hurt_by_player_memory_time last_hurt_by_mob
             ticks_since_last_hurt_by_mob invulnerable_time current_explosion_impact_pos
             current_impulse_context_reset_grace_time last_explosion_impact_pos)
  # Read by `keep/2` one by one.
  @entities ~w(RootVehicle ShoulderEntityLeft ShoulderEntityRight ender_pearls)
  # What of its compounds the client sets or only a command changes.
  @kept %{
    "abilities" => ~w(flySpeed walkSpeed),
    "recipeBook" =>
      ["toBeDisplayed"] ++
        for(
          kind <- ["", "Furnace", "BlastingFurnace", "Smoker"],
          name <- ["GuiOpen", "FilteringCraftable"],
          do: "is#{kind}#{name}"
        )
  }

  # ## Import

  @doc """
  The players of the vanilla world at `source`, whose spawn is `spawn`, written
  into the new ValiMC world at `base`: `%{players: count, errors: [{file,
  reason}], left: [{dimension, {x, z}, compound}]}`, `left` the vehicles players
  were in that ValiMC does not run, which stay where they are.
  """
  def import(source, base, spawn) do
    dir = Path.join(source, @dir)

    names =
      case File.ls(dir) do
        {:ok, names} -> names
        _ -> []
      end

    uuids =
      for name <- Enum.sort(names),
          Path.extname(name) in [".dat", ".dat_old"],
          {:ok, uuid} <- [UUID.parse(Path.rootname(name))],
          uniq: true,
          do: uuid

    for uuid <- uuids, reduce: %{players: 0, errors: [], left: []} do
      report ->
        case player(source, base, spawn, uuid) do
          {:ok, left} ->
            %{report | players: report.players + 1, left: left ++ report.left}

          {:error, reason} ->
            file = file(uuid)
            Logger.warning("The player file #{file} is left aside: #{inspect(reason)}")
            %{report | errors: [{file, reason} | report.errors]}
        end
    end
  end

  defp player(source, base, spawn, uuid) do
    with {:ok, fields} <- read(source, uuid) do
      state = PlayerTag.state(fields, spawn)
      {vehicle, left} = vehicle(fields["RootVehicle"], state.dimension)

      state = %{
        state
        | root_vehicle: vehicle,
          shoulders: shoulders(fields),
          pearls: pearls(fields["ender_pearls"], uuid),
          statistics: beside(source, Statistics.file(uuid), &Statistics.decode/1),
          advancements: beside(source, Progress.file(uuid), &Progress.decode(&1, :all))
      }

      with {:ok, bytes} <- State.encode(uuid, state),
           true <- byte_size(bytes) <= State.max_bytes() || {:error, :too_large},
           :ok <- DurableFile.write(Storage.path(base, uuid), bytes),
           do: {:ok, left}
    end
  rescue
    error -> {:error, {:unreadable, Exception.message(error)}}
  end

  defp file(uuid), do: Path.join(@dir, UUID.to_string(uuid) <> ".dat")

  # The fields of a player's file, or of the one before it, as vanilla has it.
  defp read(source, uuid) do
    path = Path.join(source, file(uuid))

    with {:error, reason} <- fields(path),
         {:error, _} <- fields(path <> "_old"),
         do: {:error, reason}
  end

  defp fields(path) do
    with {:ok, bytes} <- File.read(path),
         {:ok, tag} <- NBT.read_compressed(bytes, :gzip),
         {:ok, {:compound, fields}} <- DataFix.upgrade(:player, tag),
         do: {:ok, fields}
  rescue
    error -> {:error, {:unreadable, Exception.message(error)}}
  end

  # A player's statistics or advancements; none when they do not read.
  defp beside(source, file, decode) do
    case File.read(Path.join(source, file)) do
      {:ok, text} -> decode.(text)
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  defp vehicle({:compound, %{"Entity" => {:compound, fields} = tag}}, dimension) do
    with {:live, records} <- Entity.convert(tag), true <- State.root_vehicle?(records) do
      {records, []}
    else
      _ ->
        case fields["Pos"] do
          {:list, {:double, [<<x::float-64>>, _, <<z::float-64>>]}} ->
            {nil, [{dimension, {floor(x), floor(z)}, tag}]}

          _ ->
            {nil, []}
        end
    end
  end

  defp vehicle(_none, _dimension), do: {nil, []}

  # `ServerPlayer.loadAndSpawnEnderPearls`; one that does not read is left out,
  # as vanilla does.
  defp pearls({:list, _} = list, owner) do
    for {:compound, fields} <- NBT.items(list),
        {:string, name} <- [fields["ender_pearl_dimension"]],
        {:ok, dimension} <- [Dimension.parse(name)],
        tag = {:compound, Map.delete(fields, "ender_pearl_dimension")},
        {:live, [record]} <- [Entity.convert(tag)],
        record = put_in(record.data.owner, %{uuid: owner, id: 0, player: true}),
        State.pearl?(record.uuid, record),
        into: %{},
        do: {record.uuid, {dimension, record}}
  end

  defp pearls(_none, _owner), do: %{}

  defp shoulders(fields) do
    for side <- [:left, :right],
        {:compound, _} = tag <- [fields[PlayerTag.shoulder(side)]],
        {:live, [bird]} <- [Entity.convert(tag)],
        Valimc.Player.Shoulders.valid?(%{side => bird}),
        into: %{},
        do: {side, bird}
  end

  # ## Export

  @doc "The players of the ValiMC world at `source` as vanilla's files in `destination`."
  def export(source, destination) do
    {:ok, settings} = Settings.read(source)
    mode = Map.get(settings, :default_game_mode, Settings.defaults().default_game_mode)

    written =
      Storage.reduce(source, :ok, fn {uuid, state}, :ok ->
        with :ok <- write(source, destination, uuid, state, mode), do: {:ok, :ok}
      end)

    with {:ok, :ok} <- written, do: :ok
  end

  defp write(source, destination, uuid, state, mode) do
    # Its game mode set, and what lay on its cursor or in a grid back with it.
    {:ok, inventory, _} = Inventory.close(state.inventory)
    game_mode = state.game_mode || GameMode.new(mode)
    fields = PlayerTag.of(%{state | game_mode: game_mode, inventory: inventory}, uuid)

    kept =
      case read(Path.join(source, "vanilla"), uuid) do
        {:ok, kept} -> kept
        _ -> %{}
      end

    data = kept |> keep(fields) |> Map.merge(entities(state))

    # A player without a criterion has no advancements file.
    files =
      [
        {file(uuid), NBT.write_compressed({:compound, data}, :gzip)},
        {Statistics.file(uuid), Statistics.encode(state.statistics)}
      ] ++
        if(state.advancements != %{},
          do: [{Progress.file(uuid), Progress.encode(state.advancements)}],
          else: []
        )

    Enum.reduce_while(files, :ok, fn {file, bytes}, :ok ->
      case DurableFile.write(Path.join(destination, file), bytes) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # ValiMC's `fields` over a kept file, with what of it ValiMC never had.
  defp keep(kept, fields) do
    birds =
      Map.filter(kept, fn {name, tag} ->
        name in ["ShoulderEntityLeft", "ShoulderEntityRight"] and
          not match?({:live, _}, Entity.convert(tag))
      end)

    fields =
      for {name, names} <- @kept, {:compound, saved} <- [kept[name]], reduce: fields do
        fields ->
          {:compound, ours} = fields[name]
          %{fields | name => {:compound, Map.merge(ours, Map.take(saved, names))}}
      end

    fields =
      for name <- ["Inventory", "EnderItems"], reduce: fields do
        fields -> Map.update!(fields, name, &unread(&1, kept[name]))
      end

    kept
    |> Map.drop(PlayerTag.held() ++ @entities ++ @moment)
    |> Map.merge(birds)
    |> Map.merge(fields)
  end

  # A kept list's items that ValiMC could not read, where their slots are free.
  defp unread(ours, {:list, {:compound, kept}}) do
    ours = NBT.items(ours)
    taken = for {:compound, %{"Slot" => slot}} <- ours, do: slot

    NBT.list(
      ours ++
        for(
          %{"Slot" => slot} = entry <- kept,
          slot not in taken,
          PlayerTag.stack({:compound, Map.delete(entry, "Slot")}) == nil,
          do: {:compound, entry}
        )
    )
  end

  defp unread(ours, _none), do: ours

  defp pearls(pearls) do
    flying =
      for {_, {dimension, record}} <- Enum.sort(pearls),
          {_, {:compound, fields}} <- Entity.tags([record]) do
        name = {:string, Dimension.name(dimension)}
        {:compound, Map.put(fields, "ender_pearl_dimension", name)}
      end

    if flying == [], do: %{}, else: %{"ender_pearls" => NBT.list(flying)}
  end

  defp entities(state) do
    birds =
      for {side, bird} <- state.shoulders, {_, tag} <- Entity.tags([bird]), into: %{} do
        {PlayerTag.shoulder(side), tag}
      end

    birds = Map.merge(birds, pearls(state.pearls))

    case state.root_vehicle do
      [_ | _] = records ->
        [{_, tag}] = Dimension.within(state.dimension, fn -> Entity.tags(records) end)
        vehicle = %{"Attach" => {:int_array, State.attached(records)}, "Entity" => tag}
        Map.put(birds, "RootVehicle", {:compound, vehicle})

      nil ->
        birds
    end
  end
end
