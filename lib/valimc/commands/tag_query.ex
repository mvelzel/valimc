defmodule Valimc.Commands.TagQuery do
  @moduledoc """
  What a client asks of a block entity or an entity to copy with F3+I
  (`handleBlockEntityTagQuery`, `handleEntityTagQuery`, VMC-054d). It runs as
  a command does, as the answer lies with the owner of what is asked about.
  A gamemaster is answered; an entity that is not there is not.
  """
  alias Valimc.Commands.{EntityData, Source, Targets}
  alias Valimc.Data.NBT
  alias Valimc.Player.PlayerList
  alias Valimc.Protocol.{Packets, Wire}
  alias Valimc.World.BoxEdit

  @doc "Answers question `id` of the player of `source` about `{:block, position}` or `{:entity, id}`."
  def answer(%Source{player: %{pid: pid}} = source, id, target) do
    with true <- source.level >= 2,
         {:ok, tag} <- tag(source, target),
         do: PlayerList.deliver(pid, {:packet, packet(id, tag)})

    :ok
  end

  # `saveWithoutMetadata`: neither its type nor its place.
  defp tag(source, {:block, position}) do
    case BoxEdit.data(source.dimension, [position]) do
      {:ok, %{^position => {:compound, fields}}} ->
        {:ok, {:compound, Map.drop(fields, ~w(id x y z))}}

      _ ->
        {:ok, nil}
    end
  end

  defp tag(source, {:entity, id}) do
    with entity when entity != nil <- find(source.dimension, id),
         [{_, {:compound, fields}}] <- EntityData.read([entity]),
         do: {:ok, {:compound, Map.delete(fields, "SelectedItem")}}
  end

  @doc "The player or body with network id `id` in `dimension`, or nil."
  def find(dimension, id) do
    player =
      Enum.find(
        PlayerList.all(),
        &(&1.entity_id == id and &1.dimension == dimension)
      )

    player ||
      Enum.find_value(Valimc.World.entities(dimension), fn {section, view} ->
        if view.entity_id == id, do: Targets.body(section, view)
      end)
  end

  @doc "`tag_query`: `tag`, or nothing for none and for one past what a client reads."
  def packet(id, tag) do
    Packets.packet("tag_query", [Wire.varint(id), if(tag, do: encoded(tag), else: <<0>>)])
  end

  defp encoded(tag) do
    NBT.encode_server_component(tag)
  catch
    {:nbt_error, _} -> <<0>>
  end
end
