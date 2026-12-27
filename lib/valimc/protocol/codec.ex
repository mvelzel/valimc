defmodule Valimc.Protocol.Codec do
  @moduledoc """
  Connection wire I/O (VMC-069): framing, the session cipher, bounded socket
  writes, inbound rate windows and protocol-correct rejection. Connection state
  is passed in; nothing here owns a process.
  """
  alias Valimc.Data.{Latency, Metrics}
  alias Valimc.Protocol.{Encryption, Packets, Wire}

  # A session its group hosts (VMC-077i3) has no socket: its client output
  # (frames and view changes) queues here during the group's callback, which
  # forwards it to the connection in order (`Valimc.Player.Host`).
  @outbox {__MODULE__, :outbox}
  # Why this connection ends, for its leave message (`Valimc.Player.Presence`).
  @reason {__MODULE__, :reason}

  # What a connection holds back from its client (`hold/1`): `{bytes, writes}`,
  # newest first.
  @held {__MODULE__, :held}

  # Asked at every write.
  @max_write Application.compile_env!(:valimc, :max_write_batch_bytes)

  # Messages a connection may have waiting after a write that had to wait.
  @max_waiting 1024

  @doc "Start queueing a hosted session's client output."
  def open_outbox, do: Process.put(@outbox, [])

  @doc "The queued output, newest first, or nil; the queue closes."
  def take_outbox, do: Process.delete(@outbox)

  @doc "Queue `item` (`{:frames, iodata}`, `{:view, map}`, `{:reset, map}`) for the connection."
  def out(item) do
    case Process.get(@outbox) do
      nil -> raise ArgumentError, "session output outside a hosted callback"
      items -> Process.put(@outbox, [item | items])
    end

    :ok
  end

  @doc "Remembers why this connection ends (a text or a server text component)."
  def record_reason(reason), do: Process.put(@reason, reason)

  def reason, do: Process.get(@reason)

  @doc "The recorded reason, forgotten here: a session's group passes it to the connection."
  def take_reason, do: Process.delete(@reason)

  def send_packets(state, packets),
    do: send_frames(state, Enum.map(packets, &Packets.frame(&1, state.threshold)))

  def send_frames(_state, []), do: :ok

  def send_frames(state, frames) do
    size = IO.iodata_length(frames)

    if size > @max_write,
      do: throw({:disconnect, :write_batch_too_large, state})

    write(state, frames, size)
  end

  defp write(%{socket: nil}, frames, _size), do: out({:frames, frames})

  defp write(state, frames, size) do
    case Process.get(@held) do
      nil ->
        send_now(state, frames, size)

      {held, writes} ->
        Process.put(@held, {held + size, [frames | writes]})
        if held + size > @max_write, do: release(state), else: :ok
    end
  end

  @doc """
  Hold back all this connection sends for `ms`, then send it in order. A
  `:release_held` message ends it (`release/1`); a hold under way stays as it is.
  """
  def hold(ms) do
    if Process.get(@held) == nil do
      Process.put(@held, {0, []})
      Process.send_after(self(), :release_held, ms)
    end

    :ok
  end

  @doc """
  Run `fun`, a callback's (`{:noreply, state}` or a stop), and send all it
  sends as one write; what `hold/1` holds back stays so.
  """
  def gather(fun) do
    if Process.get(@held) != nil do
      fun.()
    else
      Process.put(@held, {0, []})
      result = fun.()
      release(if elem(result, 0) == :stop, do: elem(result, 2), else: elem(result, 1))
      result
    end
  end

  @doc "Send what is held back."
  def release(state) do
    case Process.delete(@held) do
      {size, [_ | _] = writes} -> send_now(state, writes |> Enum.reverse() |> Enum.concat(), size)
      _ -> :ok
    end
  end

  defp send_now(state, frames, size) do
    bytes =
      if state.cipher,
        do: crypt_bytes(state.cipher, :encrypt, IO.iodata_to_binary(frames)),
        else: frames

    started = Latency.now()

    case :gen_tcp.send(state.socket, bytes) do
      :ok ->
        Metrics.add(:bytes_sent, size)
        Metrics.add(:packets_sent, length(frames))
        ended = Latency.now()
        Latency.record(:written, started, ended)
        if ended - started > 100_000, do: slow!(state)
        :ok

      {:error, reason} ->
        throw({:disconnect, reason, state})
    end
  end

  # A client that reads just enough to keep each write under the socket's
  # timeout would let its connection's mailbox grow without end (VMC-057a).
  defp slow!(state) do
    {:message_queue_len, waiting} = Process.info(self(), :message_queue_len)

    if waiting > @max_waiting do
      Metrics.add(:slow_clients_disconnected)
      throw({:disconnect, :overloaded, state})
    end
  end

  def crypt_bytes(nil, _, bytes), do: bytes

  def crypt_bytes(cipher, direction, bytes) do
    size = Encryption.max_chunk()

    chunks =
      Stream.unfold(bytes, fn
        <<>> ->
          nil

        remaining ->
          count = min(byte_size(remaining), size)
          <<part::binary-size(^count), tail::binary>> = remaining
          {part, tail}
      end)

    chunks
    |> Enum.map(fn chunk ->
      {:ok, transformed} = apply(Encryption, direction, [cipher, chunk])
      transformed
    end)
    |> IO.iodata_to_binary()
  end

  def reject(state, message) do
    Metrics.add(:connections_rejected)
    record_reason(message)
    if state.phase in [:handshake, :status], do: throw({:disconnect, message, state})
    say_goodbye(state, message)
    throw({:disconnect, message, state})
  end

  @doc "Tell the client why its connection ends, after all it was still to get."
  def say_goodbye(state, message) do
    payload =
      case {state.phase, message} do
        {:login, %Valimc.Protocol.ServerText{tag: tag}} ->
          Wire.string(IO.iodata_to_binary(:json.encode(Valimc.Text.to_json(tag))))

        {:login, text} ->
          Wire.string(IO.iodata_to_binary(:json.encode(%{text: text})))

        _ ->
          Wire.text_component(message)
      end

    phase = if state.phase in [:login, :configuration, :play], do: state.phase, else: :login
    name = if phase == :login, do: "login_disconnect", else: "disconnect"

    send_packets(state, [Packets.packet(name, payload, phase)])
    release(state)
  end

  @doc """
  Start counting anew in a new second. A client over `rate-limit` packets a second, averaged
  as vanilla does (`RateKickingConnection`), is disconnected; 0 is no limit.
  """
  def reset_window(state) do
    now = System.monotonic_time(:second)

    if now == state.window do
      state
    else
      rate = 0.25 * state.packets + 0.75 * state.packet_rate
      limit = Valimc.config(:rate_limit)

      if limit > 0 and rate > limit do
        Valimc.Data.LogLimit.warning(:packet_rate, fn ->
          "Player exceeded rate-limit (sent #{rate} packets per second)"
        end)

        reject(state, Valimc.Text.message("disconnect.exceeded_packet_rate"))
      end

      # The seconds without any packet.
      rate = rate * :math.pow(0.75, now - state.window - 1)
      %{state | window: now, packets: 0, packet_rate: rate, bytes: 0, logical_bytes: 0}
    end
  end
end
