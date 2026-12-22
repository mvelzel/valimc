defmodule Valimc.TestReport do
  @moduledoc """
  ExUnit formatter for `scripts/run_tests.py`: one JSON line for each finished
  module (its file, whether it is async, its seconds) and each failed test, and
  a last one with the totals, in the file `VALIMC_TEST_REPORT` names.
  """
  use GenServer

  @impl true
  def init(_opts) do
    {:ok, out} = File.open(System.fetch_env!("VALIMC_TEST_REPORT"), [:write, :utf8])
    {:ok, %{out: out, tests: 0, failed: 0}}
  end

  @impl true
  def handle_cast({:test_finished, test}, state) do
    state = if skipped?(test.state), do: state, else: %{state | tests: state.tests + 1}
    failed = match?({kind, _} when kind in [:failed, :invalid], test.state)

    if failed do
      line(state, %{failed: "#{relative(test.tags.file)}:#{test.tags.line}", name: test.name})
    end

    {:noreply, %{state | failed: state.failed + if(failed, do: 1, else: 0)}}
  end

  def handle_cast({:module_finished, module}, state) do
    micros = Enum.sum(for test <- module.tests, do: test.time)
    async = Enum.any?(module.tests, & &1.tags[:async])
    file = relative(module.file)

    line(state, %{module: inspect(module.name), file: file, async: async, seconds: micros / 1.0e6})

    {:noreply, state}
  end

  def handle_cast({:suite_finished, times}, state) do
    line(state, %{done: true, tests: state.tests, failed: state.failed, micros: times.run})
    File.close(state.out)
    {:noreply, state}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  defp skipped?({kind, _}) when kind in [:excluded, :skipped], do: true
  defp skipped?(_state), do: false

  defp relative(path), do: Path.relative_to_cwd(path)
  defp line(state, row), do: IO.puts(state.out, JSON.encode!(row))
end
