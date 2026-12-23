defmodule Valimc.World.Vibrations do
  @moduledoc """
  One vibration listener (VMC-051e, `VibrationSystem`): of the game events it
  may hear in a tick it picks one (`VibrationSelector`), lets it travel a tick
  a block and receives it. Blocks and mobs use the same listener; who listens
  says what it accepts and what it does with what it receives.

  A listener is `%{position:, radius:, tag:, candidate:, current:, delay:}`:
  `position` the point vibrations travel to, `tag` the events it can hear
  (`Valimc.Data.GameEvents.in?/2`), `candidate` the best vibration of a tick
  with that tick, `current` the one on its way with `delay` ticks to go. A
  vibration is `%{event:, at:, distance:, source:}` with the `source` of
  `Valimc.World.GameEvents`.
  """
  alias Valimc.Data.{Float32, GameEvents}
  alias Valimc.Physics.Clip
  alias Valimc.Protocol.{Packets, Particles, Wire}

  @blocks Valimc.Protocol.Data.tags()["minecraft:block"]
  states = fn tag ->
    for id <- @blocks[tag],
        state <- Valimc.Data.Blocks.states(Valimc.Data.Blocks.name(id)),
        into: MapSet.new(),
        do: state
  end

  @occludes states.("minecraft:occludes_vibration_signals")
  @dampens states.("minecraft:dampens_vibrations")
  # `Vec3.relative(direction, 1.0E-5F)` in `Direction` order.
  @nudge Float32.round(1.0e-5)
  @nudges [
    {0.0, -@nudge, 0.0},
    {0.0, @nudge, 0.0},
    {0.0, 0.0, -@nudge},
    {0.0, 0.0, @nudge},
    {-@nudge, 0.0, 0.0},
    {@nudge, 0.0, 0.0}
  ]

  @doc "A listener at `position` that hears the events of `tag` within `radius` blocks."
  def new(position, radius, tag),
    do: %{
      position: position,
      radius: radius,
      tag: tag,
      candidate: nil,
      current: nil,
      delay: 0
    }

  @doc "Whether the listener has something on its way or to pick from."
  def busy?(%{candidate: nil, current: nil}), do: false
  def busy?(_listener), do: true

  @doc """
  What the listener makes of the event `heard` (`GameEvents`), before asking
  its owner and the blocks between (`VibrationSystem.User.isValidVibration`):
  the vibration it would be, `:avoided` where the sneaking source kept it
  from being one, or nil.
  """
  def hears(%{current: nil} = listener, heard) do
    with true <- near?(listener, heard.at),
         true <- GameEvents.in?(heard.event, listener.tag),
         :ok <- valid(heard) do
      distance = Float32.round(distance(heard.at, listener.position))

      if better?(listener.candidate, distance, heard),
        do: %{event: heard.event, at: heard.at, distance: distance, source: heard.source}
    else
      :avoided -> :avoided
      _ -> nil
    end
  end

  def hears(_listener, _heard), do: nil

  @doc "Whether an event at `at` reaches the listener (`getPostableListenerPosition`)."
  def near?(%{position: {lx, ly, lz}, radius: radius}, {x, y, z}) do
    {dx, dy, dz} = {floor(lx) - floor(x), floor(ly) - floor(y), floor(lz) - floor(z)}
    dx * dx + dy * dy + dz * dz <= radius * radius
  end

  defp valid(%{source: source, block: block} = heard) do
    cond do
      source != nil and source.spectator -> nil
      source != nil and source.careful and GameEvents.in?(heard.event, :sneaking) -> :avoided
      source != nil and source.dampens -> nil
      block != nil and MapSet.member?(@dampens, block) -> nil
      true -> :ok
    end
  end

  # `VibrationSelector.shouldReplaceVibration`.
  defp better?(nil, _distance, _heard), do: true

  defp better?({kept, tick}, distance, heard) do
    tick == heard.tick and
      (distance < kept.distance or
         (distance == kept.distance and
            GameEvents.frequency(heard.event) > GameEvents.frequency(kept.event)))
  end

  @doc "The listener with `vibration` as its candidate of `tick`, if none better is."
  def offer(listener, vibration, tick) do
    if better?(listener.candidate, vibration.distance, %{event: vibration.event, tick: tick}),
      do: %{listener | candidate: {vibration, tick}},
      else: listener
  end

  @doc "A vibration of `event` from `at` that nothing stops (`forceScheduleVibration`)."
  def forced(listener, event, at, source),
    do: %{
      event: event,
      at: at,
      distance: Float32.round(distance(at, listener.position)),
      source: source
    }

  @doc """
  Whether blocks stop every line from `from` to `to`
  (`VibrationSystem.Listener.isOccluded`); `read` gives a cell's state.
  """
  def occluded?({fx, fy, fz}, {tx, ty, tz}, read) do
    from = {floor(fx) + 0.5, floor(fy) + 0.5, floor(fz) + 0.5}
    to = {floor(tx) + 0.5, floor(ty) + 0.5, floor(tz) + 0.5}
    stops? = fn cell -> MapSet.member?(@occludes, read.(cell)) end

    Enum.all?(@nudges, fn {nx, ny, nz} ->
      {x, y, z} = from
      Clip.crosses?({x + nx, y + ny, z + nz}, to, stops?)
    end)
  end

  @doc """
  One tick of the listener at game time `now` (`VibrationSystem.Ticker`):
  `{listener, started, received}` with the vibration it picked and the one
  that arrived, each or nil. One that arrived stays the current one until
  `received/1`.
  """
  def advance(listener, now) do
    {listener, started} =
      case listener do
        %{current: nil, candidate: {vibration, tick}} when tick < now ->
          delay = floor(vibration.distance)
          {%{listener | candidate: nil, current: vibration, delay: delay}, vibration}

        _ ->
          {listener, nil}
      end

    case listener do
      %{current: nil} ->
        {listener, started, nil}

      %{current: current, delay: delay} ->
        delay = max(delay - 1, 0)
        {%{listener | delay: delay}, started, if(delay == 0, do: current)}
    end
  end

  @doc "The listener after it received its vibration."
  def received(listener), do: %{listener | current: nil}

  @doc """
  The strength a sensor gives for a vibration from `at`
  (`getRedstoneStrengthForDistance` of the distance between the cells).
  """
  def strength(%{position: {lx, ly, lz}, radius: radius}, {x, y, z}) do
    from = {floor(x), floor(y), floor(z)}
    distance = Float32.round(distance(from, {floor(lx), floor(ly), floor(lz)}))
    max(1, 15 - floor(15.0 / radius * distance))
  end

  @doc """
  The particle that shows a vibration on its way from `at` to a block
  (`{:block, position}`) or an entity (`{:entity, id, height}`).
  """
  def particle({x, y, z}, target, ticks) do
    Packets.packet("level_particles", [
      Wire.varint(Particles.id("minecraft:vibration")),
      case target do
        {:block, position} -> [<<0>>, Wire.position(position)]
        {:entity, id, height} -> [<<1>>, Wire.varint(id), <<height::float-32>>]
      end,
      Wire.varint(ticks),
      <<0, 0, x::float-64, y::float-64, z::float-64, 0::128>>,
      Wire.varint(1),
      <<0>>
    ])
  end

  defp distance({ax, ay, az}, {bx, by, bz}) do
    {dx, dy, dz} = {ax - bx, ay - by, az - bz}
    :math.sqrt(dx * dx + dy * dy + dz * dz)
  end
end
