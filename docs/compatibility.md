# Compatibility

Target: vanilla Java **26.4.1 / protocol 779**. ValiMC generates and serves real
vanilla worlds, and a fresh world can be survived from the first night to the
dragon, with enchanting, brewing, trading, raids, riding, taming, maps and
advancements on the way. This page lists
what is **missing**; what works is checked against the vanilla server by the
stages in `scripts/vanilla_stages.py`, and the [checklist](tickets/done/VMC-030.md) knows of each
of vanilla's behaviours whether one does. [VMC-098](tickets/done/VMC-098.md) holds
the slices behind these rows.

| Area | Missing |
|---|---|
| Small differences | What still differs in play, commands and data packs is named with its reason in [VMC-060a](tickets/done/VMC-060a.md), [VMC-008b3](tickets/done/VMC-008b3.md) and [VMC-008b4](tickets/done/VMC-008b4.md) |
| Not planned | Reconfiguration in play, deleted chat messages and cookies, which vanilla itself never sends; the management protocol, text filtering and JMX ([VMC-098](tickets/done/VMC-098.md)) |
| Extensions | An extension API (VMC-058); Java plugins and Bedrock are out of scope |

New worlds are flat unless `generator` selects vanilla terrain; a world keeps the
generator it was created with. World and player storage is ValiMC's own log and
checkpoint format (vanilla worlds import and export through Anvil): a crash loses
at most the last frames. See [architecture](architecture.md) and
[configuration](configuration.md).
