# clankbox.nvim

An MCP (Model Context Protocol) server hosted inside a running Neovim
instance. One server per nvim: this plugin owns the protocol and the tool
registry; feature plugins contribute tools into it. Tools run in the live
editor, so they see real buffers, real cursor positions, real plugin state.

## How it works

The MCP client (Claude Code, or any stdio MCP client) spawns a dumb shim as
its server subprocess:

    nvim -l /path/to/clankbox.nvim/shim.lua

Launched from inside a `:terminal`, the shim inherits `$NVIM`, connects back
to the parent nvim over that socket, and relays each newline-delimited
JSON-RPC frame to `require("clankbox").handle()` via `nvim_exec_lua`. The
shim contains no protocol logic and no tool definitions; everything runs in
the user's live nvim. JSON decoding happens in the parent too, so wire edge
cases live in one place. Stdout carries only MCP messages; logging goes to
stderr, and a bridge failure is answered with a JSON-RPC -32603 so the
client is never left hanging on a pending id.

The protocol surface (spec revision 2025-06-18): `initialize`, `ping`,
`tools/list`, `tools/call`, silent notifications, and the standard error
codes. Tool failures are `isError` results, not protocol errors.

## Registering tools

The whole provider API is one function:

```lua
require("clankbox").register_tool("my_tool", {
  description = "One line the agent reads when listing tools.",
  inputSchema = { -- JSON Schema; omitted = an open object schema
    type = "object",
    properties = { path = { type = "string" } },
    required = { "path" },
  },
  handler = function(args)
    -- return a string (wrapped as text content), or a full MCP result
    -- table ({ content = {...}, isError = ..., structuredContent = ... });
    -- raise an error to produce an isError result for the agent
    return "done: " .. args.path
  end,
})
```

Feature plugins should depend on clankbox softly and namespace their tool
names by prefix. perijove does exactly this: when clankbox is installed, its
`setup()` registers the `notebook_*` tools via

```lua
local ok, mcp = pcall(require, "clankbox")
if ok then
  require("perijove.mcp").register_into(mcp)
end
```

and nothing breaks when clankbox is absent.

## Built-in tools

Opt in via `setup()` (optional; a server carrying only plugin-registered
tools needs no setup at all):

```lua
require("clankbox").setup({
  tools = {
    hello_world = true, -- connectivity probe / authoring template
    exec_lua = true,    -- run arbitrary Lua in this nvim
  },
})
```

SECURITY: `exec_lua` grants a connected MCP client full access to the vim
API and the host (io/os/spawn). It is the highest-leverage single tool,
which is also why it is dangerous; enable it only when you trust every
client you connect.

## Development

    make test                      # full suite, working tree
    make test-file FILE=tests/...  # one spec
    nix flake check                # the suite in the build sandbox
    nix develop                    # nvim, stylua, lua-language-server

Tests run in a fully isolated headless Neovim (`-u NONE`); the harness is a
small busted-flavored runner in `tests/harness.lua`. The protocol and
registry specs are hermetic; `tests/shim_spec.lua` exercises the real shim
end to end by spawning a child `nvim -l shim.lua` against the test nvim's
own server socket (no network, no external binaries).
