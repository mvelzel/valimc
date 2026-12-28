# VMC-046a2: where riders sit, where they get off and what becomes of a
# driver's moves, against vanilla's own (`VehicleOracle`), of boats and
# minecarts.
alias Valimc.Native
alias Valimc.Physics.Kernel
Valimc.Data.BlockFacts.install!()
Valimc.Entity.MobFacts.install!()

[path] = System.argv()
raw = path |> File.read!() |> JSON.decode!()

true =
  raw["version"] == Valimc.Data.Version.minecraft() and
    raw["server_sha1"] == Valimc.Data.Version.server_sha1()

vec = &List.to_tuple/1

size = fn type ->
  %{width: w, height: h} = Valimc.Data.EntityTypes.fetch("minecraft:" <> type)
  {w * 1.0, h * 1.0}
end

heights = [1.8, 1.5, 0.6]
poses = ["standing", "crouching", "swimming"]
air = for x <- -14..14, y <- 52..76, z <- -14..14, into: %{}, do: {{x, y, z}, 0}

view = fn cells ->
  Valimc.World.View.of(
    Enum.reduce(cells, air, fn [x, y, z, s], m -> Map.put(m, {x, y, z}, s) end)
  )
end

check = fn name, rows, got_wanted ->
  bad =
    rows
    |> Task.async_stream(
      fn row ->
        {got, wanted} = got_wanted.(row)
        if got == wanted, do: nil, else: {got, wanted, Map.delete(row, "blocks")}
      end,
      timeout: :infinity,
      ordered: true
    )
    |> Enum.flat_map(fn {:ok, bad} -> List.wrap(bad) end)

  if bad != [] do
    for one <- Enum.take(bad, 3), do: IO.inspect(one, label: name)
    raise "#{length(bad)} of #{length(rows)} #{name} differ"
  end

  length(rows)
end

seats =
  check.("seats", raw["seats"], fn row ->
    count = length(row["riders"])

    got =
      for {rider, index} <- Enum.with_index(row["riders"]) do
        type = if rider["cow"], do: "minecraft:cow", else: "minecraft:player"

        Native.vehicle_seat(
          "minecraft:" <> row["type"],
          type,
          vec.(row["position"]),
          row["yaw"],
          {index, count}
        )
      end

    {got, Enum.map(row["riders"], &vec.(&1["position"]))}
  end)

exits =
  check.("dismounts", raw["exits"], fn row ->
    gone = row["gone"]

    rider = %{
      position: vec.(row["rider"]),
      width: 0.6,
      heights: if(gone, do: [1.8], else: heights),
      yaw: row["yaw"]
    }

    way =
      cond do
        gone -> :gone
        row["type"] == "minecart" -> Valimc.Entity.Cart.forward(row["cart_yaw"], row["flipped"])
        true -> :boat
      end

    got =
      case Kernel.get_off(
             view.(row["blocks"]),
             vec.(row["vehicle"]),
             size.(row["type"]),
             rider,
             way,
             nil
           ) do
        {:ok, {place, pose}} -> {place, pose && Enum.at(poses, pose)}
        other -> other
      end

    {got, {vec.(row["off"]), row["pose"]}}
  end)

moves =
  check.("driven moves", raw["moves"], fn row ->
    {width, height} = size.("oak_boat")

    driven = %{
      position: vec.(row["position"]),
      width: width,
      height: height,
      velocity: {0.0, 0.0, 0.0},
      on_ground: row["on_ground"],
      step: 0.0,
      stuck: vec.(row["stuck"]),
      first: vec.(row["first"])
    }

    solids = if row["others"] == [], do: [], else: [vec.(row["others"])]

    got =
      case Kernel.drive(view.(row["blocks"]), driven, vec.(row["target"]), solids, nil) do
        {:ok, {:moved, _, _}} -> {false, row["target"]}
        {:ok, refused} when refused in [:wrong, :too_fast] -> {true, row["position"]}
        other -> other
      end

    {got, {row["corrected"], row["after"]}}
  end)

refused = Enum.count(raw["moves"], & &1["corrected"])

IO.puts(
  "PASS: #{seats} seatings, #{exits} dismounts and #{moves} driven moves " <>
    "(#{refused} corrected) equal vanilla's"
)
