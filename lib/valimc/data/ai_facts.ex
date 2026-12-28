defmodule Valimc.Data.AiFacts do
  @moduledoc """
  What the Elixir side reads of `ai_facts.json` (`MobAiOracle facts`):
  `Mth.atan2`'s tables, the swing packet's fields after the entity id, the
  ids of what a sulfur cube's block changes (VMC-043m6) and the sounds a
  landing on each block and its placing make (VMC-042d, VMC-097l).
  Native mobs read the whole file (`Valimc.Entity.MobFacts`).
  """
  use Valimc.Data.Facts, "registry/ai_facts.json"
  use Valimc.Data.Tags
  alias Valimc.Data.TagFacts

  double = fn hex ->
    <<v::float-64>> = Base.decode16!(hex, case: :lower)
    v
  end

  @asin @facts["atan2"]["asin"] |> Enum.map(double) |> List.to_tuple()
  @cos @facts["atan2"]["cos"] |> Enum.map(double) |> List.to_tuple()
  @swing Base.decode16!(@facts["swing_fields"], case: :lower)

  @falls @facts["step_sounds"]["types"]
         |> Enum.map(fn [volume, pitch, _wood, _step, fall, liquid, _crystal, _place] ->
           [<<volume::float-32>>, <<pitch::float-32>>] = [<<volume::32>>, <<pitch::32>>]
           if fall && not liquid, do: {fall, volume, pitch}
         end)
         |> List.to_tuple()
  @steps @facts["step_sounds"]["types"]
         |> Enum.map(fn [volume, pitch, _wood, step, _fall, liquid, _crystal, _place] ->
           [<<volume::float-32>>, <<pitch::float-32>>] = [<<volume::32>>, <<pitch::32>>]
           if not liquid, do: %{sound: step, volume: volume, pitch: pitch}
         end)
         |> List.to_tuple()
  @places @facts["step_sounds"]["types"]
          |> Enum.map(fn [volume, pitch, _wood, _step, _fall, _liquid, _crystal, place] ->
            [<<volume::float-32>>, <<pitch::float-32>>] = [<<volume::32>>, <<pitch::32>>]
            if place, do: {place, volume, pitch}
          end)
          |> List.to_tuple()
  @blocks List.to_tuple(@facts["step_sounds"]["blocks"])
  tagged(crystal(tags), do: MapSet.new(ids(tags, "block", "crystal_sound_blocks")))

  @doc """
  What a step on block `state` sounds like (`SoundType`'s step sound):
  `%{sound, volume, pitch, crystal}`, the sound event's id and whether the
  block chimes (`crystal_sound_blocks`), nil on a liquid. The sound is nil where the block has none.
  """
  def step_sound(state) do
    block = Valimc.Data.Blocks.block_id(state)
    sound = elem(@steps, elem(@blocks, block))
    sound && Map.put(sound, :crystal, MapSet.member?(crystal(), block))
  end

  @doc """
  What a landing on block `state` sounds like (`SoundType`'s fall sound):
  `{sound event id, volume, pitch}`, nil on a liquid and where the block has none.
  """
  def fall_sound(state), do: elem(@falls, elem(@blocks, Valimc.Data.Blocks.block_id(state)))

  @doc """
  What placing block `state` sounds like (`SoundType`'s place sound):
  `{sound event id, volume, pitch}`, or nil.
  """
  def place_sound(state), do: elem(@places, elem(@blocks, Valimc.Data.Blocks.block_id(state)))

  tagged(cubes(tags),
    do:
      for(
        archetype <-
          TagFacts.read!("registry/ai_facts.json", tags)["sulfur_cube_archetypes"]["archetypes"],
        modifier <- archetype["modifiers"],
        into: MapSet.new(),
        do: modifier["id"]
      )
  )

  @doc "The ids of the attribute modifiers sulfur cubes' archetypes add."
  def cube_modifiers, do: cubes()

  @doc "`Mth.atan2`'s `ASIN_TAB` or `COS_TAB`."
  def atan2_table(:asin), do: @asin
  def atan2_table(:cos), do: @cos

  @doc """
  `ClientboundSwingAnimationPacket`'s fields after the entity id for a swing
  of `hand` (`:main_hand` or `:off_hand`, the hand's id first).
  """
  def swing_fields(:main_hand), do: @swing

  def swing_fields(:off_hand) do
    <<0, rest::binary>> = @swing
    <<1, rest::binary>>
  end

  # `SwingAnimationType`'s ids.
  @types [:none, :whack, :stab]

  @doc "The swing animation named `name` (`SwingAnimationType.byName`), or nil."
  def swing_type(name), do: Enum.find(@types, &(Atom.to_string(&1) == name))

  @doc "The fields of a swing with an animation of its own, `duration` ticks long."
  def swing_fields(hand, type, duration) do
    hand = if hand == :off_hand, do: 1, else: 0
    [hand, Enum.find_index(@types, &(&1 == type)), varint(duration)]
  end

  defp varint(n) when n < 128, do: <<n>>
  defp varint(n), do: [<<1::1, n::7>> | varint(Bitwise.bsr(n, 7))]
end
