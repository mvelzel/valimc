defmodule Mix.Tasks.Valimc.Restore do
  @shortdoc "Put a backup in a world's place"
  @moduledoc """
      mix valimc.restore BACKUP WORLD

  See `Valimc.Storage.Restore`. Run with the server stopped.
  """
  use Mix.Task

  @impl true
  def run(args) do
    Mix.Task.run("app.config")
    Valimc.Storage.Restore.cli(args)
  end
end
