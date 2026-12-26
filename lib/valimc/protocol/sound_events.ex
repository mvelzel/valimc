defmodule Valimc.Protocol.SoundEvents do
  @moduledoc """
  The sound events there are to send: the registry's by their ids, and those that data
  packs wrote in the elements of other registries (VMC-008c1), which have no id and go
  out as they are (`ByteBufCodecs.holder`). Such a one is known by its name, with its
  range in blocks behind a space where it has one (`Valimc.Data.Registries.sound/1`),
  and in facts by a number that only this server knows.
  """
  use Valimc.Data.Tags
  alias Valimc.Data.{BuiltinRegistries, Registries}
  alias Valimc.Protocol.Wire

  @registry "minecraft:sound_event"
  tagged own(tags) do
    ids = Registries.own_sounds(tags)
    %{ids: ids, names: Map.new(ids, fn {name, id} -> {id, name} end)}
  end

  @doc "The number of the sound `name`; one there is not raises."
  def id(name), do: BuiltinRegistries.id(@registry, name) || Map.fetch!(own().ids, name)

  @doc "A sound, by its name or number, as a packet holds it."
  def holder(id) when is_integer(id) do
    case own().names do
      %{^id => name} -> direct(name)
      _ -> Wire.varint(id + 1)
    end
  end

  def holder(name) do
    case BuiltinRegistries.id(@registry, name) do
      nil -> direct(name)
      id -> Wire.varint(id + 1)
    end
  end

  @doc "A sound by its name as a packet holds one that is in no registry."
  def direct(name) do
    case parted(name) do
      {name, nil} -> [Wire.varint(0), Wire.string(name), <<0>>]
      {name, range} -> [Wire.varint(0), Wire.string(name), <<1, range::float-32>>]
    end
  end

  @doc "How far a sound at `volume` is heard, in blocks (`SoundEvent.getRange`)."
  def range(sound, volume) do
    with name when is_binary(name) <- if(is_integer(sound), do: own().names[sound], else: sound),
         {_, range} when range != nil <- parted(name) do
      range
    else
      _ -> max(volume, 1.0) * 16.0
    end
  end

  defp parted(name) do
    case String.split(name, " ") do
      [name] -> {name, nil}
      [name, range] -> {name, String.to_float(range)}
    end
  end
end
