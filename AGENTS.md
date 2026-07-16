# clankbox: agent notes

An MCP server hosted inside a running Neovim, plus the dumb stdio shim that
connects clients to it. Read README.md for the architecture; this file
records the working conventions.

## Conventions

- Lua is 2-space indented; run `stylua` (devShell provides it) before
  committing.
- Red-green TDD: write the failing spec first, then the code. Run with
  `make test` (working tree) or `make test-file FILE=...` for one spec.
- `make` may be missing from PATH in some sandboxes; the direct invocation is
  `nvim --headless -u NONE -i NONE -l tests/run.lua [spec]`.
- No em dashes and no unicode arrows in authored prose or docs.

## Layer boundaries (enforced, not aspirational)

- `shim.lua` is a dumb pipe. It holds NO protocol logic and NO tool
  definitions; it only relays raw frames between stdio and the parent nvim.
  If a change needs the shim to understand a message, it belongs in
  `lua/clankbox/init.lua` instead.
- `lua/clankbox/init.lua` owns the JSON-RPC dispatch, the MCP methods, and
  the tool registry. It knows nothing about any particular tool.
- Tools are plain def tables `{ description, inputSchema, handler }`.
  Built-ins live in `lua/clankbox/tools/`, one module per tool, loaded only
  when enabled through `setup()`. External plugins (perijove, weave)
  register theirs at runtime through `register_tool()` and are never
  required from here: the dependency arrow points INTO clankbox only.

## Testing gotchas

- The registry is module-persistent; specs call `mcp._reset()` in
  `before_each` (or at spec start/end) so tool sets never leak across specs.
- `tests/shim_spec.lua` spawns a real child nvim over a unix pipe
  (`vim.fn.serverstart()` + `jobstart` with `$NVIM` set). It needs no
  network and no binaries beyond `vim.v.progpath`, so it must never
  self-skip.
