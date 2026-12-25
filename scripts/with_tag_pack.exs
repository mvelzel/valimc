# Another check under the tags of a data pack (VMC-008b1): what `TagPack run` had
# vanilla say of the same tags. A new world of the server starts this way.
#
#   mix run --no-start scripts/with_tag_pack.exs WORLD check_x.exs ARGS...
alias Valimc.Commands.Datapacks
alias Valimc.Data.Tags
alias Valimc.Menus.Recipes
alias Valimc.Protocol.Data
alias Valimc.Storage.{DataPack, PackTags}

Code.require_file("compiled_check.exs", __DIR__)
[world, script | args] = System.argv()
:ok = Application.ensure_loaded(:valimc)
packs = [%DataPack{id: "vanilla", name: "vanilla"} | DataPack.discover(world)]
2 = length(packs)
tags = PackTags.load(packs)
true = tags != Tags.vanilla()
Tags.publish(Tags.prepare(tags))
Data.load!()
{recipes, []} = Datapacks.recipes(packs)
Recipes.use_table(recipes)
# A check that starts a server of its own gives its world the pack.
Application.put_env(:valimc, :tag_pack, Path.join(world, "datapacks"))
System.argv(args)
CompiledCheck.compile(Path.join(__DIR__, script)).main()
