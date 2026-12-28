defmodule Valimc.World.SectionMonitor do
  @moduledoc """
  A section's monitor of a process, whose end its group tells that section alone.

  A group's sections watch the same processes: one player's connection, the generation
  scheduler. Each has its own monitor, and all of them fire at once. A plain `:DOWN` names no
  section, and showing every one to every section held a group of 400 up for most of a second.
  """

  @doc "Watch `pid` for section `key`: its group gets `{{:section_down, key}, ref, :process, pid, reason}`."
  def watch(pid, key), do: Process.monitor(pid, tag: {:section_down, key})
end
