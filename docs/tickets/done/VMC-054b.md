# VMC-054b — Dialogs

Status: Done
Milestone: M7
Depends on: [VMC-054a](VMC-054a.md). Slice 054b of [VMC-098](../VMC-098.md).

A dialog is a screen with text, inputs and buttons that the server describes and the client draws.
ValiMC shows vanilla's three; what a command writes in place was refused, and in the text of an
item or a sign it went to the client unread, which leaves the server if it cannot read it.

- `Valimc.Text.Dialog` reads what vanilla's codec reads and writes what it writes: all five
  dialogs, bodies, inputs and button actions. `/dialog show`, `show_dialog` in any text and a clicked
  sign use it.
- What a button does is the client's: it runs a command with the player's rights, opens a link, or
  sends `custom_click_action`. Vanilla logs that one and does nothing more, and so does ValiMC. It is
  where a plugin will listen (M8).
- A cookie nobody asked for ends the connection, as in vanilla.
- Reasons for refusing a dialog are in ValiMC's words, under vanilla's message.

Dialogs of packs, and the tags `pause_screen_additions` and `quick_actions` that put them on the pause
screen and behind the quick actions key, are [VMC-008c6](VMC-008c6.md).

Result: 8,000 random dialogs, 1,340 of them malformed, are read, refused and written as vanilla
does (stage `dialogs`).

Client scenarios:

1. `/dialog show @s {type:"multi_action",title:"Pick",inputs:[{key:"name",type:"text",label:"Name"}],actions:[{label:"Say",action:{type:"dynamic/run_command",template:"say $(name)"}},{label:"Link",action:{type:"open_url",url:"https://example.com"}}]}`:
   the field takes text, "Say" sends it as chat, "Link" asks before it opens.
2. A waxed sign, placed by an operator, whose line has a `show_dialog` opens that dialog on a click.

Client runs of M7 (2026-12-26), all passed: a dialog takes text, says it, asks before a link, and
opens from a waxed sign.
