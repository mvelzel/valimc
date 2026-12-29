# Everything vanilla has against the checklist (VMC-030, `ChecklistOracle`).
#
# `scripts/checklist.json` holds what was judged by hand and
# `scripts/checklist_methods.json` which stages run which of Mojang's methods
# (`checklist_methods.py`). A status is one of
#
#     {"tested": "a stage" or "test/file.exs"}
#     {"partial": "what lacks", "in": "VMC-…"}  {"missing": "what", "in": "VMC-…"}
#     {"none": "why the server has nothing to do"}
#
# A behaviour (`Class.method`) has its own status, else is nothing for a server
# if its method is that for the whole kind, else is tested by the stages that
# run it, else has its method's. An entry of a registry has its own status, else
# the registry's. Running a method is evidence, not proof: what it does and we do
# not is named by hand, found by reading and in play.
defmodule Valimc.Check.Checklist do
  @list "scripts/checklist.json"
  @methods "scripts/checklist_methods.json"
  @kinds ~w(tested partial missing none)

  def run(path, options) do
    vanilla = read(path)
    list = read(@list)
    methods = read(@methods)

    behaviours =
      for {kind, found} <- vanilla["behaviours"], {name, users} <- found do
        method = name |> String.split(".") |> List.last()

        general = get_in(list, ["methods", kind, method])

        status =
          get_in(list, ["behaviours", kind, name]) || (none?(general) && general) ||
            ran(methods[name]) || general

        {kind, name, users, status}
      end

    entries =
      for {registry, names} <- registries(vanilla), name <- names do
        judged = list["registries"][registry]
        {registry, name, [name], judged && (judged["entries"][name] || judged["all"])}
      end

    all = Enum.sort(behaviours ++ entries)
    problems = unknown(all) ++ stale(list, vanilla) ++ wrong(all) ++ commands(all)
    Enum.each(problems, &IO.puts/1)
    if "--open" in options, do: open(all)
    totals(behaviours, entries)
    if problems != [], do: System.halt(1)
  end

  defp read(path), do: path |> File.read!() |> JSON.decode!()

  # The dispenser's behaviours are a map in the code, and the commands and the
  # packets of play are generated facts, not registries.
  defp registries(vanilla) do
    packets = read("priv/protocol/packets.json")["play"]
    commands = read("priv/commands/tree.json")["children"]

    Map.merge(vanilla["registries"], %{
      "dispenser" => Map.keys(vanilla["dispensers"]),
      "command" => Enum.map(commands, & &1["name"]),
      "packet from the client" => plain(packets["serverbound"]),
      "packet to the client" => plain(packets["clientbound"])
    })
  end

  defp plain(packets),
    do: for({"minecraft:" <> name, _} <- packets, do: name)

  defp none?(status), do: is_map_key(status || %{}, "none")

  defp ran(nil), do: nil
  defp ran([stage | _]), do: %{"tested" => stage}

  defp unknown(all),
    do: for({kind, name, _, nil} <- all, do: "no status: #{kind} #{name}")

  defp stale(list, vanilla) do
    registries = registries(vanilla)

    for(
      {kind, judged} <- list["behaviours"],
      {name, _} <- judged,
      not is_map_key(vanilla["behaviours"][kind], name),
      do: "not in vanilla: #{kind} #{name}"
    ) ++
      for {registry, judged} <- list["registries"],
          {name, _} <- judged["entries"] || %{},
          name not in Map.get(registries, registry, []),
          do: "not in vanilla: #{registry} #{name}"
  end

  defp wrong(all) do
    {stages, 0} = System.cmd("python3", ["scripts/check_vanilla.py", "--list"])
    stages = stages |> String.split() |> MapSet.new() |> MapSet.put("tcp")

    for {kind, name, _, %{} = status} <- all, problem = fault(status, stages), uniq: true do
      "#{problem}: #{kind} #{name}"
    end
  end

  # What our own catalog answers is not left to the list.
  defp commands(all) do
    ours = Valimc.Commands.registry()
    # Vanilla's second names of a command.
    again = %{
      "tell" => "msg",
      "w" => "msg",
      "tm" => "teammsg",
      "tp" => "teleport",
      "xp" => "experience"
    }

    for {"command", name, _, status} <- all,
        there <- [is_map_key(ours, Map.get(again, name, name))],
        there == (is_map_key(status, "missing") or none?(status)),
        do: "the catalog #{if there, do: "has", else: "lacks"} it: command #{name}"
  end

  defp fault(%{"tested" => "test/" <> _ = file}, _),
    do: if(not File.exists?(file), do: "no such test #{file}")

  defp fault(%{"tested" => stage}, stages),
    do: if(stage not in stages, do: "no such stage #{stage}")

  defp fault(%{"in" => "VMC-" <> _}, _), do: nil
  defp fault(%{"none" => _}, _), do: nil
  defp fault(status, _), do: "no ticket or status #{inspect(status)}"

  defp open(all) do
    for {kind, name, _, %{"in" => ticket} = status} <- all do
      [state] = Map.keys(status) -- ["in"]
      IO.puts("#{ticket} #{state} #{kind} #{name}: #{status[state]}")
    end
  end

  defp totals(behaviours, entries),
    do: IO.puts("PASS: behaviours: #{count(behaviours)}; registry entries: #{count(entries)}")

  defp count(entries) do
    counts =
      Enum.frequencies_by(entries, fn {_, _, _, status} ->
        Enum.find(@kinds, "no status", &is_map_key(status || %{}, &1))
      end)

    needed = length(entries) - Map.get(counts, "none", 0)
    share = Float.round(100 * Map.get(counts, "tested", 0) / max(needed, 1), 1)
    shown = for kind <- @kinds, do: "#{Map.get(counts, kind, 0)} #{kind}"
    "#{Enum.join(shown, ", ")} (#{share}% of a server's part tested)"
  end
end

[path | options] = System.argv()
Valimc.Check.Checklist.run(path, options)
