# VMC-054a — What a client is asked before it plays

Status: Done
Milestone: M7
Depends on: VMC-010h. Slice 054a of [VMC-098](../VMC-098.md).

`Net.Welcome` holds vanilla's configuration tasks: the server's name for the F3 screen, the link of
the pause screen (`bug-report-link`), the code of conduct and the resource pack, read once at the start.

- **Code of conduct**: the client's language, else English, else the first file. Colours and the last
  line's end are dropped as vanilla does. A missing folder stops the start.
- **Resource pack**: the id of `resource-pack-id` or made of the address; the older
  `resource-pack-hash`; the prompt as a text component. Who rejects a required one is turned away,
  also when the answer comes later, in play.
- **Time**: vanilla waits without end and only sends keepalives. Here a client that is asked has half
  an hour, then the login's own time counts again, so that nobody holds a connection for nothing.

Decided: a client is not asked again for a code of conduct it accepted; it remembers that itself.

Result: 300 offers of a pack and 200 codes of conduct, with the settings and files written in
random ways, are vanilla's packet for packet (stage `server_settings`).

Client runs of M7 (2026-12-26), all passed: the code of conduct, the resource pack and the links
are asked and shown.
