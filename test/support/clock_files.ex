defmodule Valimc.ClockFiles do
  @moduledoc "Clock files as earlier versions wrote them."

  @doc "The body of a file of today as version 5 wrote it: its two clocks without names."
  def version_5(bytes) do
    body = binary_part(bytes, 0, byte_size(bytes) - 32)

    <<"VMCLOCK", 6, head::binary-size(13), 2::16, 19::16, "minecraft:overworld",
      overworld::binary-size(17), 17::16, "minecraft:the_end", the_end::binary-size(17),
      rest::binary>> = body

    <<"VMCLOCK", 5, head::binary, 2, overworld::binary, the_end::binary, rest::binary>>
  end

  def signed(body), do: body <> :crypto.hash(:sha256, body)
end
