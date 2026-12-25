defmodule Valimc.Commands.Source do
  @moduledoc """
  A command source (VMC-053, VMC-077o), vanilla's `CommandSourceStack`, as a
  plain value: permission level, the entity it runs as (`player`, a player's
  projection with its connection's `pid`, or `entity`, any other's as
  `Valimc.Commands.Targets` gives it, or neither), dimension, position, rotation and
  anchor, display name, the sink its feedback goes to and whether it is
  silent. A command runs in its own process (VMC-077a) and reads everything
  it needs from its source: no connection state, no `self()` identity and no
  process-dictionary dimension.

  Sinks: `{:player, pid}` (the player's connection, in order), `:log` (the
  console's English lines) and `{:collect, pid, ref}` (RCON, whose client
  collects `{ref, text}` messages after the command) and `{:components, pid,
  ref}`, which gets each message as its component.

  A command block (`kind: :command_block`, VMC-053r2) is named by the component
  `display`, and hears of successes and tells operators by its own game rules
  (`Valimc.Commands.Feedback`).
  """

  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt
  alias Valimc.Data.{Float32, Grid, Mth}
  alias Valimc.Commands.Parser.Coordinates
  alias Valimc.Text.Error
  alias Valimc.Text
  alias Valimc.World.Scoreboard.Names

  @pi Float32.round(:math.pi())

  defstruct [
    :level,
    :player,
    :entity,
    :name,
    # Its name as a component, where that is more than `name`.
    :display,
    :position,
    :rotation,
    :dimension,
    :sink,
    # The game time its commands see, where that is not the current one.
    :time,
    # The holder `*` stands for in score text, when it is not the source.
    :recipient,
    anchor: :feet,
    # `CommandResultCallback`s, called in order with each command's `(success,
    # result)`: `/execute store`, and whoever runs a command for its result.
    callbacks: [],
    silent: false,
    # The texts its player signed, by argument (`CommandSigningContext`, VMC-009).
    signed: %{},
    kind: :player
  ]

  @doc "The source of a command its player runs (built in its session; feedback goes to its connection)."
  def player(state) do
    player = Map.put(state.player, :pid, state.connection)

    %__MODULE__{
      level: Valimc.Admin.Permissions.level(player),
      player: player,
      name: player.name,
      position: {player.x, player.y, player.z},
      rotation: {player.yaw, player.pitch},
      dimension: Map.get(player, :dimension, :overworld),
      sink: {:player, state.connection}
    }
  end

  @doc """
  The server console (VMC-010f), vanilla's `MinecraftServer.createCommandSourceStack`:
  permission level 4, named Server, at the world spawn in its dimension
  (`findRespawnDimension`), with no player; its feedback is logged.
  """
  def console, do: server_source("Server", :console, :log)

  @doc """
  RCON (VMC-010g), vanilla's `RconConsoleSource`: as the console, named Rcon;
  its feedback is collected by the calling process (`collect/1`).
  """
  def rcon, do: server_source("Rcon", :rcon, {:collect, self(), make_ref()})

  defp server_source(name, kind, sink) do
    pose = Valimc.World.Spawn.pose()
    {x, y, z} = {pose.x, pose.y, pose.z}

    %__MODULE__{
      level: 4,
      name: name,
      kind: kind,
      sink: sink,
      position: {floor(x) * 1.0, floor(y) * 1.0, floor(z) * 1.0},
      rotation: {0.0, 0.0},
      dimension: Valimc.World.Spawn.dimension()
    }
  end

  @doc "The game time `source` sees (`Level.getGameTime`)."
  def game_time(%__MODULE__{time: nil}), do: Valimc.World.GameTick.current()
  def game_time(%__MODULE__{time: time}), do: time

  @doc "The texts a collecting source received, in order (RCON's reply)."
  def collect(%__MODULE__{sink: {:collect, _pid, ref}}), do: collect(ref, [])

  defp collect(ref, texts) do
    receive do
      {^ref, text} -> collect(ref, [texts, text])
    after
      0 -> IO.iodata_to_binary(texts)
    end
  end

  @doc "Calls `fun` with the success and result of what `source` runs, after its other callbacks."
  def with_callback(%__MODULE__{} = source, fun) when is_function(fun, 2),
    do: %{source | callbacks: source.callbacks ++ [fun]}

  def console?(%__MODULE__{kind: kind}), do: kind == :console

  @doc "The executing player, or `permissions.requires.player` (`getPlayerOrException`)."
  def player!(%__MODULE__{player: nil}), do: Error.fail!("permissions.requires.player")
  def player!(%__MODULE__{player: player}), do: player

  @doc "The entity it runs as (`getEntity`), or nil."
  def entity(%__MODULE__{player: player, entity: entity}), do: player || entity

  @doc "The executing entity (`getEntityOrException`)."
  def entity!(%__MODULE__{} = source),
    do: entity(source) || Error.fail!("permissions.requires.entity")

  @doc "`source` running as `entity`, a player or a body (`withEntity`)."
  def with_entity(%__MODULE__{} = source, %{kind: :body} = body),
    do: %{source | player: nil, entity: body, name: body.name}

  def with_entity(%__MODULE__{} = source, player),
    do: %{source | player: player, entity: nil, name: player.name}

  @doc "The place `anchor` (`:feet` or `:eyes`) names on `entity` standing at `position`."
  def anchored(position, _entity, :feet), do: position
  def anchored(position, nil, :eyes), do: position
  def anchored({x, y, z}, entity, :eyes), do: {x, y + eye_height(entity), z}

  defp eye_height(%{kind: :body, eye_height: height}), do: height

  defp eye_height(player) do
    {:ok, size} = Valimc.Living.PlayerBody.dimensions(player)
    size["eye_height"]
  end

  @doc "The rotation from `from` to `to` (`CommandSourceStack.facing`), `{yaw, pitch}`."
  def facing({x, y, z}, {tx, ty, tz}) do
    {dx, dy, dz} = {tx - x, ty - y, tz - z}
    horizontal = :math.sqrt(dx * dx + dz * dz)
    degrees = fn angle -> Float32.round(angle * 180.0 / @pi) end

    {Mth.wrap(Float32.round(degrees.(Mth.atan2(dz, dx)) - 90.0)),
     Mth.wrap(-degrees.(Mth.atan2(dy, horizontal)))}
  end

  @doc "A source for parsing only (the parse oracle), at a permission level."
  def parse_only(level),
    do: %__MODULE__{
      level: level,
      name: "",
      position: {0.0, 0.0, 0.0},
      rotation: {0.0, 0.0},
      dimension: :overworld,
      sink: :log
    }

  def display_name(%__MODULE__{player: nil, entity: nil} = source),
    do: source.display || Text.literal(source.name)

  def display_name(%__MODULE__{player: nil, entity: entity}), do: display_name(entity)
  def display_name(%__MODULE__{player: player}), do: Names.player(player.name, player.uuid)
  # A body (VMC-043a) by its custom name or type, an item (VMC-043a1) by its stack.
  def display_name(%{kind: :body} = body), do: Names.entity(body.type, body.uuid, body.display)

  def display_name(%{name: name, uuid: uuid}), do: Names.player(name, uuid)

  def position(%__MODULE__{} = source, coordinates),
    do: Coordinates.position(coordinates, origin(source, coordinates), source.rotation)

  @doc "`Vec2Argument.getVec2`: `{x, z}`, as floats."
  def vec2(%__MODULE__{position: {x, _, z}}, {:world, [at_x, at_z]}) do
    [x, z] =
      for {{relative, value}, origin} <- [{at_x, x}, {at_z, z}],
          do: Float32.round(if(relative, do: value + origin, else: value) * 1.0)

    {x, z}
  end

  def block_pos(%__MODULE__{} = source, coordinates),
    do: Coordinates.block(coordinates, origin(source, coordinates), source.rotation)

  # Local coordinates start at the source's anchor.
  defp origin(source, {:local, _, _, _}),
    do: anchored(source.position, entity(source), source.anchor)

  defp origin(source, _world), do: source.position

  @doc """
  A block position inside the world (`Level.isInWorldBounds`: the build height,
  and within 30,000,000 blocks horizontally), else `argument.pos.outofworld`.
  """
  def block_in_world!(%__MODULE__{} = source, coordinates) do
    {x, y, z} = block_pos(source, coordinates)

    unless Valimc.World.Chunk.valid_y?(y) and x >= -30_000_000 and x < 30_000_000 and
             z >= -30_000_000 and z < 30_000_000,
           do: Error.fail!("argument.pos.outofworld")

    {x, y, z}
  end

  @doc """
  A block position in a loaded chunk (`BlockPosArgument.getLoadedBlockPos`),
  else `argument.pos.unloaded`, or `argument.pos.outofworld` for a height the
  world does not have.
  """
  def block_loaded!(%__MODULE__{} = source, coordinates) do
    {x, y, z} = position = block_pos(source, coordinates)
    {min_y, height} = Valimc.World.Dimension.bounds(source.dimension)
    at = {x, min_y, z}

    unless x in -30_000_000..29_999_999 and z in -30_000_000..29_999_999 and
             match?({:ok, _}, Valimc.World.BoxEdit.read(source.dimension, at, at)),
           do: Error.fail!("argument.pos.unloaded")

    unless y in min_y..(min_y + height - 1), do: Error.fail!("argument.pos.outofworld")

    position
  end

  @doc """
  The running region owner of `key` in the source's dimension; a region that
  is not loaded is not started (`argument.pos.unloaded` for the caller).
  """
  def owner(%__MODULE__{dimension: dimension}, key),
    do: Valimc.World.existing_owner(Grid.section(dimension, key, :section))

  def self?(%__MODULE__{} = source, target),
    do: match?(%{uuid: uuid} when uuid == target.uuid, entity(source))
end
