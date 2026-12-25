defmodule Valimc.Protocol.RegistryFormats.Particle do
  @moduledoc """
  A particle with what its kind needs (`ParticleTypes.CODEC`), as the elements of
  registries write it (VMC-008c2).
  """
  use Valimc.Data.Facts, "registry/tag_files.json"
  import Valimc.Protocol.RegistryFormats.Reader
  alias Valimc.Protocol.ItemData
  alias Valimc.Protocol.RegistryFormats.Blocks
  alias Valimc.Text

  @kinds @facts["entries"]["minecraft:particle_type"]
  @blocks ~w(block block_marker falling_dust dust_pillar block_crumble)

  def read(json) do
    kind = type(json)

    if ("minecraft:" <> kind) not in @kinds,
      do: refuse("Unknown registry key in minecraft:particle_type: minecraft:#{kind}")

    typed(kind, take(json, options(kind)))
  end

  defp options(kind) when kind in @blocks, do: [{"block_state", :required, &Blocks.state/1}]

  defp options("dust"), do: [{"color", :required, &rgb/1}, scale()]

  defp options("dust_color_transition"),
    do: [{"from_color", :required, &rgb/1}, {"to_color", :required, &rgb/1}, scale()]

  defp options(kind) when kind in ~w(effect instant_effect),
    do: [{"color", {:default, {:int, -1}}, &rgb/1}, power()]

  defp options("dragon_breath"), do: [power()]

  defp options(kind) when kind in ~w(entity_effect tinted_leaves flash),
    do: [{"color", :required, &argb/1}]

  defp options("sculk_charge"), do: [{"roll", :required, &float/1}]
  defp options("shriek"), do: [{"delay", :required, &int/1}]
  defp options("item"), do: [{"item", :required, &item/1}]

  defp options(kind) when kind in ~w(geyser geyser_plume),
    do: [{"water_blocks", :required, &positive/1}]

  defp options(kind) when kind in ~w(geyser_base geyser_poof),
    do: [{"burst_impulse_base", :required, &float/1} | options("geyser")]

  defp options("trail") do
    [
      {"target", :required, &vector/1},
      {"color", :required, &rgb/1},
      {"duration", :required, &positive/1}
    ]
  end

  defp options("vibration") do
    [{"destination", :required, &destination/1}, {"arrival_in_ticks", :required, &int/1}]
  end

  defp options(_plain), do: []

  defp scale, do: {"scale", :required, &float_in(&1, 0.01, 4.0)}
  defp power, do: {"power", {:default, float(1)}, &float/1}

  defp destination(json) do
    case type(json) do
      "block" ->
        typed("block", take(json, [{"pos", :required, &Blocks.offset/1}]))

      "entity" ->
        refuse("Entity position sources are not allowed")

      other ->
        refuse("Unknown registry key in minecraft:position_source_type: minecraft:#{other}")
    end
  end

  # A number, or red, green and blue (and how solid) from 0 to 1.
  defp rgb(json) when is_list(json), do: color([1.0 | channels(json, 3)])
  defp rgb(json), do: int(json)

  defp argb(json) when is_list(json) do
    [red, green, blue, alpha] = channels(json, 4)
    color([alpha, red, green, blue])
  end

  defp argb(json), do: int(json)

  defp channels(json, count), do: json |> fixed(count, &float/1) |> Enum.map(&number/1)

  defp color(channels) do
    <<color::signed-32>> = for c <- channels, into: <<>>, do: <<floor(c * 255.0)::8>>
    {:int, color}
  end

  defp item(json) do
    json |> Text.from_json() |> ItemData.template() |> ItemData.template_tag()
  catch
    {:component_error, reason} -> refuse("Not an item: #{inspect(reason)}")
  end
end
