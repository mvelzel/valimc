defmodule Valimc.World.ChestMenus do
  @moduledoc """
  A joined chest inside one group (VMC-032b). Each half keeps its own 27-slot
  entry and revision; the menu concatenates them in vanilla's order. Plans
  replace both entries before returning any resource to the group, whose
  existing frame commits them together with the hosted player's inventory.
  A section outside the group is never read as authority.
  """
  alias Valimc.Blocks.{Chest, Lock}
  alias Valimc.Data.Grid
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Menus.MenuAccess

  alias Valimc.World.{
    Blocks,
    ContainerClicks,
    Containers,
    ContainerViewers,
    RegionData,
    SectionMonitor
  }

  alias Valimc.World.Section.Menus

  def handle(sections, key, {:menu, epoch, viewer, position, grant}) when is_map(grant) do
    with false <- grant.kind != :open and alone?(sections, key, viewer, grant[:view_ref]),
         {:ok, positions} <- joined(sections, key, epoch, position) do
      menu(sections, key, viewer, position, positions, grant)
    else
      true -> :pass
      result -> result
    end
  end

  def handle(sections, key, {:container_click, epoch, viewer, ref, position, actor, click}) do
    with false <- alone?(sections, key, viewer, ref),
         {:ok, positions} <- joined(sections, key, epoch, position) do
      click(sections, viewer, ref, position, positions, actor, click)
    else
      true -> :pass
      result -> result
    end
  end

  def handle(_, _, _), do: :pass

  # A chest that was single as it was opened shows its own slots, though it
  # was joined since (VMC-060a).
  defp alone?(sections, key, viewer, ref),
    do: ContainerViewers.alone?(sections[key].container_viewers, viewer, ref)

  defp joined(sections, key, epoch, position) do
    resource = sections[key]

    if resource.epoch == epoch and Valimc.World.Section.valid_block_query?([position], :any) and
         section(position) == key do
      block = Blocks.get(resource.blocks, position)

      if Chest.ordinary?(block) and not Chest.single?(block) do
        other = Chest.connected_position(block, position)
        positions = Chest.positions(block, position, &block(sections, &1))

        cond do
          not readable?(sections, other) ->
            {:reply, Valimc.Data.Error.retry(:chest_owner_pending), sections}

          length(positions) == 2 ->
            {:ok, positions}

          true ->
            :pass
        end
      else
        :pass
      end
    else
      :pass
    end
  end

  defp menu(sections, key, viewer, position, positions, grant) do
    block = block(sections, position)
    now = System.monotonic_time(:millisecond)

    with :ok <- available(sections, positions),
         provisional = %{rows: 6, slots: Tuple.duplicate(nil, 54), revision: nil},
         decision <-
           MenuAccess.authorize(
             :chest,
             block,
             provisional,
             above(sections, positions),
             position,
             grant,
             now
           ),
         true <- (is_tuple(decision) and elem(decision, 0) == :chest) or decision == :valid,
         true <-
           grant.kind == :open or
             Enum.all?(positions, fn at ->
               MenuAccess.valid_view?(
                 :chest,
                 block(sections, at),
                 MenuAccess.reach(grant),
                 grant.eye,
                 at
               )
             end) or {:error, :invalid_menu_context},
         :ok <- unlocked(sections, positions, block, grant),
         :ok <- sealed(sections, positions, grant) do
      unpack = grant.kind == :open and grant.mode != :spectator

      prepared =
        Enum.reduce(positions, sections, fn at, acc ->
          Map.update!(acc, section(at), &RegionData.prepare_chest(&1, at, unpack))
        end)

      with {:ok, entry} <- entry(prepared, positions),
           decision <-
             MenuAccess.authorize(
               :chest,
               block,
               entry,
               above(prepared, positions),
               position,
               grant,
               now
             ),
           {:ok, next} <- subscribe(prepared, key, viewer, position, positions, grant, decision) do
        {:reply, decision, next}
      else
        {:error, _} = error -> {:reply, error, sections}
      end
    else
      false -> {:reply, decision(sections, position, positions, grant, now), sections}
      {:locked, _, _, _} = locked -> {:reply, locked, sections}
      :sealed -> {:reply, :sealed, sections}
      {:error, _} = error -> {:reply, error, sections}
    end
  end

  # Both halves' locks open, before either's loot is rolled (VMC-051f2). The
  # refusal bears the pair's name and sounds between the two.
  defp unlocked(sections, positions, block, %{kind: :open} = grant) do
    halves = for at <- positions, do: Menus.tags(sections[section(at)], at, block)

    if Enum.all?(halves, &Lock.opens?(&1[:lock], grant.mode, grant[:key])) do
      :ok
    else
      [{ax, ay, az}, {bx, _, bz}] = positions
      name = Enum.find_value(halves, & &1[:name])
      entry = if name, do: %{rows: 6, name: name}, else: %{rows: 6}
      {:locked, block, entry, {(ax + bx + 1) / 2, ay + 0.5, (az + bz + 1) / 2}}
    end
  end

  defp unlocked(_sections, _positions, _block, _grant), do: :ok

  # A half whose loot was never rolled keeps a spectator out (VMC-016b2).
  defp sealed(sections, positions, %{kind: :open, mode: :spectator}) do
    if Enum.any?(positions, &Menus.sealed?(sections[section(&1)], &1)), do: :sealed, else: :ok
  end

  defp sealed(_sections, _positions, _grant), do: :ok

  defp decision(sections, position, positions, grant, now) do
    entry = %{rows: 6, slots: Tuple.duplicate(nil, 54), revision: nil}

    MenuAccess.authorize(
      :chest,
      block(sections, position),
      entry,
      above(sections, positions),
      position,
      grant,
      now
    )
  end

  defp subscribe(sections, key, viewer, position, positions, grant, decision) do
    if grant[:menu] == :chest and
         (decision == :valid or match?({:chest, _, _}, decision)) do
      origin = {self(), sections[key].epoch}
      ref = grant[:view_ref]

      with :ok <- preflight(sections, viewer, ref, position, positions, grant, origin) do
        Enum.reduce_while(Enum.group_by(positions, &section/1), {:ok, sections}, fn {part, local},
                                                                                    {:ok, acc} ->
          resource = acc[part]
          view = resource.container_viewers.views[viewer]
          revisions = Map.new(local, &{&1, resource.containers.entries[&1].revision})
          opener = grant.mode != :spectator

          result =
            cond do
              grant.kind == :subscribe and is_reference(ref) ->
                monitor =
                  if view && view.ref == ref,
                    do: view.monitor,
                    else: SectionMonitor.watch(viewer, part)

                case ContainerViewers.register(
                       resource.container_viewers,
                       viewer,
                       ref,
                       monitor,
                       position,
                       opener,
                       revisions,
                       origin
                     ) do
                  {:ok, _, _, _} = result ->
                    {:ok,
                     Valimc.World.Section.Rules.apply_container_viewers(
                       resource,
                       result_viewers(result)
                     )}

                  error ->
                    if view == nil or view.monitor != monitor,
                      do: Process.demonitor(monitor, [:flush])

                    error
                end

              view != nil and view.ref == ref and view.position == position and
                  view.opener == opener ->
                {:ok,
                 %{
                   resource
                   | container_viewers:
                       ContainerViewers.observed(
                         resource.container_viewers,
                         viewer,
                         ref,
                         revisions
                       )
                 }}

              true ->
                {:error, :stale_container_view}
            end

          case result do
            {:ok, resource} -> {:cont, {:ok, Map.put(acc, part, resource)}}
            error -> {:halt, error}
          end
        end)
      end
    else
      {:ok, sections}
    end
  end

  defp preflight(sections, viewer, ref, position, positions, grant, origin) do
    if grant.kind == :subscribe do
      Enum.reduce_while(Enum.group_by(positions, &section/1), :ok, fn {part, local}, :ok ->
        resource = sections[part]
        view = resource.container_viewers.views[viewer]
        monitor = if view && view.ref == ref, do: view.monitor, else: make_ref()
        revisions = Map.new(local, &{&1, resource.containers.entries[&1].revision})

        case ContainerViewers.register(
               resource.container_viewers,
               viewer,
               ref,
               monitor,
               position,
               grant.mode != :spectator,
               revisions,
               origin
             ) do
          {:ok, _, _, _} -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    else
      :ok
    end
  end

  defp result_viewers({:ok, viewers, retired, lids}), do: {viewers, retired, lids}

  defp click(sections, viewer, ref, position, positions, actor, click) do
    now = System.monotonic_time(:millisecond)

    with :ok <- available(sections, positions),
         :ok <-
           MenuAccess.authorize_action(:chest, block(sections, position), position, actor, now),
         true <-
           Enum.all?(positions, fn at ->
             view = sections[section(at)].container_viewers.views[viewer]

             view != nil and view.ref == ref and view.position == position and
               MenuAccess.valid_view?(
                 :chest,
                 block(sections, at),
                 MenuAccess.reach(actor),
                 actor.eye,
                 at
               )
           end) or {:error, :stale_container_view},
         {:ok, entry} <- entry(sections, positions),
         {:ok, slots, inventory, drops} <-
           ContainerClicks.plan(
             entry,
             click.inventory,
             click.action,
             click.slot,
             click.button,
             Map.get(click, :drops, false)
           ),
         {:ok, next} <- replace(sections, positions, slots),
         {:ok, entry} <- entry(next, positions) do
      next =
        Enum.reduce(Enum.uniq(Enum.map(positions, &section/1)), next, fn part, acc ->
          resource = acc[part]
          revisions = Map.take(entry.revision, Enum.filter(positions, &(section(&1) == part)))

          resource = %{
            resource
            | container_viewers:
                ContainerViewers.observed(resource.container_viewers, viewer, ref, revisions)
          }

          resource =
            Enum.reduce(
              Enum.filter(positions, &(section(&1) == part)),
              resource,
              &Valimc.World.Section.Rules.notify_container_changed(&2, &1)
            )

          Map.put(acc, part, resource)
        end)

      {:reply, {:ok, inventory, entry, [], drops}, next}
    else
      {:error, _} = error -> {:reply, error, sections}
    end
  end

  defp replace(sections, positions, slots) do
    positions
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, sections}, fn {at, index}, {:ok, acc} ->
      key = section(at)
      resource = acc[key]
      entry = resource.containers.entries[at]
      half = slots |> Tuple.to_list() |> Enum.slice(index * 27, 27) |> List.to_tuple()

      if half == entry.slots do
        {:cont, {:ok, acc}}
      else
        case Containers.replace(resource.containers, at, entry.revision, half) do
          {:ok, containers, _} ->
            {:cont, {:ok, Map.put(acc, key, %{resource | containers: containers})}}

          error ->
            {:halt, error}
        end
      end
    end)
  end

  defp entry(sections, positions) do
    with {:ok, entry} <-
           Containers.chest_view(positions, &sections[section(&1)].containers.entries[&1]) do
      {:ok,
       Map.put(
         entry,
         :owners,
         Enum.map(positions, &{self(), sections[section(&1)].epoch}) |> Enum.uniq()
       )}
    end
  end

  defp available(sections, positions) do
    if Enum.all?(positions, fn at ->
         resource = sections[section(at)]

         resource != nil and Valimc.World.Section.write_busy(resource) == nil and
           not MapSet.member?(
             resource.generation.absent,
             Grid.chunk_key(elem(at, 0), elem(at, 2))
           )
       end), do: :ok, else: Valimc.Data.Error.retry(:chest_busy)
  end

  defp above(sections, positions) do
    Enum.find_value(positions, 0, fn {x, y, z} ->
      above = block(sections, {x, y + 1, z})
      resource = sections[section({x, y, z})]
      cat = resource != nil and cat_on?(resource, {x, y, z})
      if cat or MenuAccess.obstructed?(above, false), do: if(cat, do: :cat, else: above)
    end)
  end

  @doc """
  Whether a cat sits on the chest at `position` of the section `resource`
  (VMC-043h, `ChestBlock.isCatSittingOnChest`), which keeps the chest shut.
  """
  def cat_on?(%{entities: %{store: store}}, {x, y, z}) do
    Store.has_type?(store, "minecraft:cat") and
      store
      |> Store.in_chunks(for(dx <- -1..1, dz <- -1..1, do: Grid.chunk_key(x + dx, z + dz)), :mob)
      |> Enum.any?(fn
        {_, %{entity: e, body: %{type: "minecraft:cat", data: %{sitting: true}} = body}} ->
          {x0, y0, z0, x1, y1, z1} = Body.box(body, {e.x, e.y, e.z})
          x0 < x + 1 and x1 > x and y0 < y + 2 and y1 > y + 1 and z0 < z + 1 and z1 > z

        _ ->
          false
      end)
  end

  defp block(sections, position) do
    case sections[section(position)] do
      nil -> nil
      resource -> Blocks.get(resource.blocks, position)
    end
  end

  defp readable?(sections, {x, _, z} = at) do
    case sections[section(at)] do
      nil -> false
      resource -> not MapSet.member?(resource.generation.absent, Grid.chunk_key(x, z))
    end
  end

  defp section({x, _, z}), do: Grid.region_key(Grid.chunk_key(x, z))
end
