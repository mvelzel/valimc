defmodule Valimc.Entity.Bucketable do
  @moduledoc """
  Fish, axolotl, tadpole (VMC-043e8) and sulfur cube (VMC-043m6) bucket data, as
  `Bucketable` and the families' save/load methods. Pure body/item changes; the owning group removes or
  releases the body with the player's held stack in its existing callback.
  """
  import Bitwise
  alias Valimc.Data.JavaRandom
  alias Valimc.Entity.{Body, Creation, EntityTag, Leashes, Mob, Store}
  alias Valimc.Protocol.{ItemStack, ItemTypes}

  @types Valimc.Data.BucketFacts.types()
  @items Map.new(@types, fn {type, row} -> {ItemTypes.id(row["item"]), type} end)
  # Those whose bucket keeps their age.
  @aged ["minecraft:axolotl", "minecraft:tadpole"]
  # The bucket each type is taken with: one of water, a cube's empty.
  @buckets Map.new(@types, fn {type, row} -> {type, ItemTypes.id(row["taken_with"])} end)
  @cube "minecraft:sulfur_cube"

  def type(item), do: @items[item]

  @doc """
  What the bucket `item` pours before its mob comes out: `:water`, `:none`
  (a cube's holds no fluid), nil for no mob's bucket.
  """
  def pours(item) do
    if type = @items[item],
      do: if(@types[type]["content"] == "minecraft:water", do: :water, else: :none)
  end

  @doc "The sound of emptying the bucket `item` (`MobBucketItem.emptySound`)."
  def empty_sound(item), do: @types[@items[item]]["empty_sound"]

  @doc "`bucketMobPickup`: only a live bucketable and its bucket."
  def interact(%Body{type: type, mob: %Mob{} = mob} = body, %{
        item: %ItemStack{item_id: item}
      }) do
    if @buckets[type] == item and Mob.alive?(mob) and catchable?(body) do
      stack = capture(body)
      {body, drops, free} = if mob.leash, do: Leashes.drop(body), else: {body, [], []}
      sound = @types[type]["pickup_sound"]

      {:ok, body,
       Leashes.outcome(
         hand: {:capture, stack},
         discard: true,
         events: [Leashes.sound(sound, "neutral", 1.0, 1.0)],
         drops: drops,
         free: free
       )}
    else
      :pass
    end
  end

  def interact(_body, _request), do: :pass

  # A cube is grown and not lit (`SulfurCube.mobInteract`).
  defp catchable?(%{type: @cube, data: %{age: age, fuse: fuse}}), do: age >= 0 and fuse < 0
  defp catchable?(_body), do: true

  @doc "Whether a bucket takes mobs of `type`."
  def bucketable?(type), do: Map.has_key?(@types, type)

  @doc "The bucket item, its name/variant components and modelled entity data."
  def capture(%Body{type: type, mob: mob} = body) when is_map_key(@types, type) do
    data = %{"Health" => {:float, <<mob.living.health.value::float-32>>}}

    data =
      Enum.reduce(
        [
          {"NoAI", mob.no_ai},
          {"NoGravity", body.no_gravity},
          {"PersistenceRequired", mob.persistent}
        ],
        data,
        fn {name, value}, data -> if value, do: Map.put(data, name, {:byte, 1}), else: data end
      )

    data =
      cond do
        type in @aged ->
          Map.merge(data, %{
            "Age" => {:int, body.data.age},
            "AgeLocked" => {:byte, if(body.data.age_locked, do: 1, else: 0)}
          })

        type == @cube ->
          Map.merge(data, %{
            "age" => {:int, body.data.age},
            "age_locked" => {:byte, if(body.data.age_locked, do: 1, else: 0)}
          })

        true ->
          data
      end

    data = if type == "minecraft:axolotl", do: cooldown(data, mob.ai), else: data

    components =
      variants(body)
      |> Map.put("minecraft:bucket_entity_data", {:compound, data})

    components =
      if body.custom_name,
        do: Map.put(components, "minecraft:custom_name", body.custom_name),
        else: components

    %{ItemStack.new(@types[type]["item"]) | components: components}
  end

  defp cooldown(data, %{memories: %{has_hunting_cooldown: {_, ttl}}}) when is_integer(ttl),
    do: Map.put(data, "HuntingCooldown", {:long, ttl})

  defp cooldown(data, _), do: data

  defp variants(%{type: "minecraft:salmon", data: data}),
    do: %{"minecraft:salmon/size" => data.size}

  defp variants(%{type: "minecraft:axolotl", data: data}),
    do: %{"minecraft:axolotl/variant" => data.variant}

  defp variants(%{type: "minecraft:tropical_fish", data: %{variant: packed}}),
    do: %{
      "minecraft:tropical_fish/pattern" => band(packed, 0xFFFF),
      "minecraft:tropical_fish/base_color" => band(packed >>> 16, 255),
      "minecraft:tropical_fish/pattern_color" => band(packed >>> 24, 255)
    }

  defp variants(%{type: @cube, mob: %{equipment: %{body: %ItemStack{} = held}}}),
    do: %{"minecraft:sulfur_cube_content" => held}

  defp variants(_body), do: %{}

  @doc "`MobBucketItem.spawn`: apply the item components and its bucket tag to a new body."
  def release(%ItemStack{item_id: item} = stack) do
    with type when is_binary(type) <- type(item),
         {:ok, body} <- Body.new(type) do
      tag =
        case ItemStack.component(stack, "minecraft:bucket_entity_data") do
          {:compound, fields} -> fields
          _ -> %{}
        end

      # These shared flags have no modelled body semantics yet. Refuse an
      # explicitly requested flag rather than silently losing it on release.
      if Enum.any?(~w(Silent Glowing Invulnerable), &(number(tag[&1], 0) != 0)) do
        {:error, :unsupported_bucket_flags}
      else
        {:ok, restore(body, stack, tag)}
      end
    else
      _ -> {:error, :not_mob_bucket}
    end
  end

  @doc """
  `MobBucketItem.spawn` of `stack` as `uuid` at `{x, y, z}`: the spawn
  finished for a bucket (its family's, `Native.mob_finalize/2`, on the
  level's `random` after the facing it draws), then its saved components and
  data. `{:ok, body, random}`.
  """
  def spawn(stack, uuid, at, random) do
    with {:ok, loaded} <- release(stack),
         {:ok, initial} <- Body.new(loaded.type) do
      {f, random} = JavaRandom.next_float(random)
      yaw = Creation.yaw(f)

      initial = %{
        initial
        | yaw: yaw,
          head_yaw: yaw,
          pitch: 0.0,
          mob: %{initial.mob | finalize: :bucket}
      }

      {:ok, {[{record, nil, []}], [random]}} =
        Valimc.Native.mob_finalize(
          [{0, nil, nil, nil, Store.body_record(initial, uuid, at)}],
          [random]
        )

      {:ok, made} = Body.restore(record)

      {:compound, tag} =
        ItemStack.component(stack, "minecraft:bucket_entity_data") || {:compound, %{}}

      {:ok, restore(made, stack, tag), random}
    end
  end

  defp restore(%Body{type: type, mob: mob} = body, stack, tag) do
    health = mob.living.health
    value = min(health.maximum, max(0.0, number(tag["Health"], health.value)))
    health = %{health | value: value * 1.0}

    mob = %{
      mob
      | living: %{mob.living | health: health},
        no_ai: number(tag["NoAI"], 0) != 0,
        persistent: number(tag["PersistenceRequired"], 0) != 0
    }

    data = Map.put(body.data, :from_bucket, true)

    data =
      case type do
        "minecraft:salmon" ->
          Map.put(data, :size, component(stack, "salmon/size", data.size))

        "minecraft:axolotl" ->
          data
          |> Map.put(:variant, component(stack, "axolotl/variant", data.variant))
          |> aged(tag)

        "minecraft:tadpole" ->
          aged(data, tag)

        @cube ->
          data
          |> Map.put(:age, trunc(number(tag["age"], 0)))
          |> Map.put(:age_locked, number(tag["age_locked"], 0) != 0)

        "minecraft:tropical_fish" ->
          pattern = component(stack, "tropical_fish/pattern", band(data.variant, 0xFFFF))
          base = component(stack, "tropical_fish/base_color", band(data.variant >>> 16, 255))
          color = component(stack, "tropical_fish/pattern_color", band(data.variant >>> 24, 255))
          Map.put(data, :variant, pattern + (base <<< 16) + (color <<< 24))

        _ ->
          data
      end

    mob =
      case type do
        "minecraft:axolotl" -> restore_cooldown(mob, tag["HuntingCooldown"])
        @cube -> hold(mob, ItemStack.component(stack, "minecraft:sulfur_cube_content"))
        _ -> mob
      end

    %{
      body
      | mob: mob,
        data: data,
        no_gravity: number(tag["NoGravity"], 0) != 0,
        custom_name: ItemStack.component(stack, "minecraft:custom_name")
    }
  end

  defp aged(data, tag) do
    data
    |> Map.put(:age, trunc(number(tag["Age"], 0)))
    |> Map.put(:age_locked, number(tag["AgeLocked"], 0) != 0)
  end

  # `setSulfurCubeContent`: the block in it, which it always drops.
  defp hold(mob, content) do
    %{equipment: worn, drop_chances: chances} = EntityTag.held(@cube, content) |> held()

    %{
      mob
      | equipment: Map.merge(mob.equipment, worn),
        drop_chances: Map.merge(mob.drop_chances, chances)
    }
  end

  defp held(given), do: Map.merge(%{equipment: %{}, drop_chances: %{}}, given)

  defp restore_cooldown(mob, value) do
    ttl = if value != nil, do: trunc(number(value, 0))

    update = fn memories ->
      if ttl != nil,
        do: Map.put(memories, :has_hunting_cooldown, {true, ttl}),
        else: Map.delete(memories, :has_hunting_cooldown)
    end

    <<seed::signed-64, _::binary>> = :crypto.strong_rand_bytes(16)
    kept = mob.ai || %{random: JavaRandom.new(seed)}
    %{mob | ai: Map.put(kept, :memories, update.(Map.get(kept, :memories, %{})))}
  end

  defp component(stack, name, default),
    do: ItemStack.component(stack, "minecraft:" <> name) || default

  defp number({type, n}, _default) when type in [:byte, :short, :int, :long], do: n
  defp number({:float, <<n::float-32>>}, _default), do: n
  defp number({:double, <<n::float-64>>}, _default), do: n
  defp number(_, default), do: default
end
