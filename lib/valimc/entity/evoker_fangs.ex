defmodule Valimc.Entity.EvokerFangs do
  @moduledoc """
  Evoker fangs (VMC-044d3), as vanilla's `EvokerFangs` ticks them on the
  server: an evoker's spell conjures them with a warmup (a step in its line
  or ring). Once the warmup runs out they snap (entity event 4, once), eight
  ticks later they bite every living entity in their box widened by 0.2 to
  the sides, and 22 ticks after the snap they are gone.

  A bite deals 6: `magic` without an owner, else `indirect_magic` (the fangs
  dealing it for their owner), never to the owner or the owner's allies
  (`isAlliedTo`: illager friends, and vexes an illager friend owns). Their
  owner and warmup are saved.
  """
  alias Valimc.Data.EntityTypes
  alias Valimc.Entity.Body

  @type_name "minecraft:evoker_fangs"
  @vex "minecraft:vex"
  @evoker "minecraft:evoker"
  @damage 6.0

  @doc "The fangs' type."
  def type, do: @type_name

  @doc "Its data and defaults (`EvokerFangs`' fields)."
  def data, do: %{owner: nil, world_tick: nil, warmup: 0, life: 22, sent: false}

  @doc """
  Fangs for `owner` (`%{uuid, id, player, type}` or nil) facing `yaw` that
  snap after `warmup` ticks.
  """
  def new(owner, yaw, warmup) do
    {:ok, body} = Body.new(@type_name)
    %{body | yaw: yaw * 1.0, data: %{body.data | owner: owner, warmup: warmup}}
  end

  @doc "The fangs' box at `{x, y, z}` (half a block across, 0.8 high)."
  def box({x, y, z}) do
    %{width: w, height: h} = EntityTypes.fetch(@type_name)
    half = Valimc.Data.Float32.round(w) / 2
    {x - half, y, z - half, x + half, y + Valimc.Data.Float32.round(h), z + half}
  end

  @doc """
  One server tick of the fangs at `position` over the living entities
  `living` (`%{ref, uuid, position, box, type}`; a vex's `owner` uuid with
  it): `{:keep, body, effects}` or `{:remove, effects}`, effects
  `{:hurt, target, type, amount}` and `{:event, 4}`.
  """
  def tick(%Body{data: d} = body, position, living, team \\ fn _ -> nil end) do
    warmup = d.warmup - 1

    if warmup >= 0 do
      {:keep, put(body, %{warmup: warmup}), []}
    else
      bites = if warmup == -8, do: bites(d.owner, position, living, team), else: []
      events = if d.sent, do: [], else: [{:event, 4}]
      life = d.life - 1
      effects = bites ++ events

      if life < 0,
        do: {:remove, effects},
        else: {:keep, put(body, %{warmup: warmup, life: life, sent: true}), effects}
    end
  end

  defp put(%Body{data: d} = body, changes), do: %{body | data: Map.merge(d, changes)}

  defp bites(owner, position, living, team) do
    {x0, y0, z0, x1, y1, z1} = box(position)
    reach = {x0 - 0.2, y0, z0 - 0.2, x1 + 0.2, y1, z1 + 0.2}

    for target <- living,
        Valimc.Data.Box.intersects?(reach, target.box),
        owner == nil or target.uuid != owner.uuid,
        not allied?(owner, target, living, team) do
      {:hurt, target, if(owner, do: :indirect_magic, else: :magic), @damage}
    end
  end

  @doc """
  Whether `owner` is allied to `target` (`Entity.isAlliedTo`): `team` gives
  the team of a uuid (nil: none), and one team's members are allies. Illager
  friends without a team consider each other allies, and an evoker its own
  vexes and those of its allies (`Evoker.considersEntityAsAlly`, the vex's
  owner looked up among `living`).
  """
  def allied?(owner, target, living, team \\ fn _ -> nil end)
  def allied?(nil, _target, _living, _team), do: false

  def allied?(owner, target, living, team) do
    ally?(owner, target, team) or
      (owner[:type] == @evoker and target.type == @vex and
         owned_by_ally?(owner, target, living, team))
  end

  defp ally?(owner, other, team) do
    case {team.(owner.uuid), team.(other.uuid)} do
      {nil, nil} -> friend?(owner[:type]) and friend?(other.type)
      {same, same} -> true
      _ -> false
    end
  end

  defp owned_by_ally?(owner, target, living, team) do
    case Map.get(target, :owner) do
      nil ->
        false

      uuid when uuid == owner.uuid ->
        true

      uuid ->
        Enum.any?(living, &(&1.uuid == uuid and ally?(owner, &1, team)))
    end
  end

  defp friend?(type) when is_binary(type), do: EntityTypes.tag?(type, "illager_friends")
  defp friend?(_), do: false
end
