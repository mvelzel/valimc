# Gliding (VMC-046e, GlideOracle): the velocity a glide leaves
# (`updateFallFlyingMovement`), what a wall that took its speed does, and
# which stacks glide in which slot, against vanilla.
alias Valimc.Native
alias Valimc.Player.Gliding
alias Valimc.Protocol.ItemStack

[path] = System.argv()
data = path |> File.read!() |> :json.decode()

double = fn hex ->
  <<v::float-64>> = Base.decode16!(hex, case: :lower)
  v
end

vector = fn [x, y, z] -> {double.(x), double.(y), double.(z)} end
bits = fn {x, y, z} -> <<x::float-64, y::float-64, z::float-64>> end

unless length(data["glides"]) >= 700 and length(data["walls"]) >= 60,
  do: raise("Incomplete glides")

for c <- data["glides"] do
  {_, vy, _} = v = vector.(c["initial"])
  gravity = if c["slow"] and vy <= 0.0, do: 0.01, else: 0.08
  args = {v, double.(c["pitch"]), double.(c["yaw"]), gravity}
  {:ok, got} = Native.physics_player_parity(:glide, args)

  if bits.(got) != bits.(vector.(c["velocity"])),
    do:
      raise("Glide #{inspect(args)}: #{inspect(got)}, vanilla #{inspect(vector.(c["velocity"]))}")
end

for c <- data["walls"] do
  args = {vector.(c["before"]), vector.(c["after"]), c["collided"]}
  {:ok, damage} = Native.physics_player_parity(:wall_damage, args)

  if damage != double.(c["damage"]),
    do: raise("Wall #{inspect(args)}: #{damage}, vanilla #{double.(c["damage"])}")

  sound = if c["sound"] != :null, do: c["sound"]
  if Gliding.wall_sound(damage) != sound, do: raise("Wall sound of #{damage}: #{inspect(sound)}")
end

slots = ~w(mainhand offhand feet legs chest head)

for c <- data["gliders"] do
  "minecraft:" <> name = c["item"]
  stack = ItemStack.new(name)

  put = fn stack, wanted, component, value ->
    has = ItemStack.component(stack, component) != nil

    cond do
      wanted == has -> stack
      wanted -> put_in(stack.components[component], value)
      true -> %{stack | removed: MapSet.put(stack.removed, component)}
    end
  end

  stack =
    stack
    |> put.(c["glider"], "minecraft:glider", :unit)
    |> put.(c["equippable"], "minecraft:equippable", nil)
    |> put.(c["unbreakable"], "minecraft:unbreakable", :unit)

  stack =
    if c["damage"] > 0,
      do: put_in(stack.components["minecraft:damage"], c["damage"]),
      else: stack

  got = for {slot, i} <- Enum.with_index(slots), Gliding.glides?(stack, i), do: slot
  if got != c["slots"], do: raise("#{inspect(c)}: glides in #{inspect(got)}")
end

IO.puts(
  "PASS: #{length(data["glides"])} glides, #{length(data["walls"])} walls and #{length(data["gliders"])} stacks equal vanilla's."
)
