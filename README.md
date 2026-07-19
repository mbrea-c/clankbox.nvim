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
JSON-RPC frame to `require("clankbox").shim_handle()` via `nvim_exec_lua`.
The shim contains no protocol logic and no tool definitions; everything runs
in the user's live nvim. JSON decoding happens in the parent too, so wire
edge cases live in one place. Stdout carries only MCP messages; logging goes
to stderr, and a bridge failure is answered with a JSON-RPC -32603 so the
client is never left hanging on a pending id.

Async tools make responses arrive out of band: nvim refuses to initiate rpc
toward a server-accepted channel, so the parent queues late responses per
shim and the shim polls for them (every 50ms, only while calls are pending).
The shim keeps reading stdin the whole time, so sync calls are served while
an async call is open, and responses may legally arrive out of order — ids
disambiguate, per JSON-RPC.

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

A tool that cannot answer synchronously (waiting on a subprocess, a server
round trip) sets `async = true`; its handler takes `(args, respond)` and must
call `respond(ret)` exactly once — later is fine, but always from the main
loop (`vim.schedule` out of uv callbacks). The editor never blocks while the
response is pending. A throw before responding becomes the tool error; extra
`respond` calls are ignored.

```lua
require("clankbox").register_tool("my_slow_tool", {
  description = "Answers when the work actually finishes.",
  async = true,
  handler = function(args, respond)
    start_something(args, function(result)
      respond(result)
    end)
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
