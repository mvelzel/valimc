defmodule Valimc.World.TickPipeline do
  @moduledoc """
  One region tick in fixed phases (VMC-066), on the owner's game tick:
  scheduled block ticks, random ticks, block events (VMC-048b), entities
  (VMC-077h), moving pistons', bells', conduits', potent sulfur's and hives'
  block entities (VMC-048b, VMC-044e5, VMC-045d, VMC-043j2), hoppers (VMC-049a) and jukeboxes
  (VMC-032c6), then cooking.
  Block ticks and item motion run only in chunks a simulation ticket covers,
  including each cooking processor (VMC-080j). Phases never wait for storage
  (VMC-063); a full write queue defers their commits to a later tick.
  """
  alias Valimc.World.{RegionData, Tickets}

  # A phase takes all of a group's sections before the next begins, and each
  # section's sibling effects are delivered before the next section is entered,
  # so hoppers observe what this tick's dispensers changed across a section
  # line. The mobs' turns are apart from the entities before and after them:
  # they run side by side (`Valimc.World.MobTurns`).
  # The blocks' phase begins the tick (`Region.blocks/3`).
  def before_mobs, do: [:events]
  def after_mobs, do: [:pistons, :hoppers, :cooking]
  def phases, do: [:blocks] ++ before_mobs() ++ [:entities] ++ after_mobs()
  def run(resource, :events, _tick, _now), do: RegionData.block_events(resource)
  def run(resource, :entities, _tick, now), do: RegionData.item_tick(resource, now)

  def run(resource, :pistons, tick, _now) do
    resource
    |> RegionData.moving_pistons()
    |> RegionData.bells()
    |> RegionData.springs(tick)
    |> RegionData.hives(tick)
    |> RegionData.brushing(tick)
  end

  # Jukeboxes tick after the hoppers that fill or empty them (VMC-032c6).
  def run(resource, :hoppers, _tick, _now),
    do: resource |> RegionData.hoppers() |> RegionData.jukeboxes()

  def run(resource, :cooking, _tick, now),
    do: simulated(resource, &RegionData.cooking_tick(&1, now))

  @doc """
  Whether `phase` would leave the section as it is, so its group need not
  enter it (VMC-081j, VMC-100): block events, moving pistons, bells, hoppers
  and cooking act only in simulated chunks and only where there are any, and a
  section that simulates nothing changes in its entity phase only by a drop or
  a portal arrival waiting, or by views its tracking has not passed
  (`RegionData.entities_idle?/1`).
  """
  def idle?(resource, :entities), do: RegionData.entities_idle?(resource)
  def idle?(%{block_events: []}, :events), do: true

  def idle?(resource, phase),
    do: not Tickets.simulating?(resource.tickets) or still?(resource, phase)

  defp still?(resource, :pistons), do: RegionData.machines_still?(resource)

  defp still?(resource, :hoppers),
    do:
      map_size(resource.containers.entries) == 0 and
        resource.entities.store.spatial.vehicles == %{}

  defp still?(resource, :cooking), do: RegionData.cooking_still?(resource)
  defp still?(_resource, _phase), do: false

  # The runtime selects eligible processors within a partially active section.
  defp simulated(resource, phases),
    do: if(Tickets.simulating?(resource.tickets), do: phases.(resource), else: resource)
end
