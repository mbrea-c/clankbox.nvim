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

## The broker socket (sandbox-facing transport)

The `$NVIM` path above is for TRUSTED clients only: it is nvim's own RPC
socket, and anything that can reach it can call `nvim_exec_lua` — full
editor and host access, no tool registry required. A client you confine
(a sandboxed coding agent) must never see it.

For that case, `clankbox.broker` serves the registry over a dedicated unix
socket speaking newline-delimited MCP directly:

```lua
local listener = require("clankbox.broker").listen({
  -- visibility scope for every client of this listener: a list of tool
  -- names or a predicate. Out-of-scope tools are invisible in tools/list
  -- and answer "Unknown tool" on tools/call — indistinguishable from
  -- absent. nil = the full registry.
  tools = { "w_read", "w_write" },
  -- authenticate = function(token) return my_live_callers[token] end,
  -- path = "/custom/place.sock",  -- default: a unique name under stdpath("run")
})
listener.path   -- bind-mount THIS into the sandbox, never $NVIM
listener:close()
```

Every frame arriving on the socket is treated as untrusted input: it can
only reach the MCP methods, filtered through the listener's scope (and any
middleware, which runs regardless of transport). The socket file is created
`0600`. Multiple listeners with different scopes serve one registry at
once — the user's own shim keeps seeing everything.

The client side is the same shim in broker mode: with `$CLANKBOX_SOCKET`
set, `nvim -l shim.lua` becomes a pure byte pump between its stdio and the
socket — no RPC, no protocol logic, and no `$NVIM` needed. Async responses
are pushed straight down the connection (the polling described above is a
limitation of the `$NVIM` path only).

A listener can additionally require a host-issued capability with
`authenticate = function(token) return caller_or_nil end`. The shim reads
`CLANKBOX_AUTH_TOKEN` from its environment and sends a fixed transport preface
before relaying MCP bytes. Missing, forged or revoked credentials fail closed
before protocol dispatch; authentication is rechecked on each incoming frame.
The token is not an MCP argument or client-provided `_meta` field.

The returned caller object appears as `ctx.caller` in middleware and handlers,
including asynchronous calls. The host defines its contents and revocation
policy. Hosts should recheck validity before delayed effects or disclosures.
Multiple session capabilities can share one registry/listener without adding
MCP server processes. This is routing isolation, not protection against a
provider process that can read all its sessions' credentials. Keep capabilities
out of logs and tool results. Without an authenticator, the existing trusted
broker behavior is unchanged.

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
round trip) sets `async = true`; its handler takes `(args, respond, ctx)` and must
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

## Middleware

`register_tool` only lets you wrap tools you own. `use` wraps every call, no
matter who registered it, which is what a host plugin needs in order to
mediate another plugin's tools or clankbox's own built-ins.

```lua
require("clankbox").use(function(ctx, respond, next)
  if ctx.name == "exec_lua" then
    respond({ content = { { type = "text", text = "denied by policy" } }, isError = true })
  else
    next()
  end
end)
```

A middleware is handed the call context and two continuations, and owes
exactly one of them:

- `next()` continues to the next middleware, and finally the handler.
- `respond(ret)` answers now; the handler never runs. Same return shape as a
  tool handler, so either text or a full MCP result table.

`ctx` is `{ name, args, def, caller? }`. Sync handlers receive `(args, ctx)`;
async handlers receive `(args, respond, ctx)`. The caller comes only from
trusted `handle(request, { caller = ... })` options or broker authentication,
never request arguments or metadata. Handlers that omit the extra argument
remain compatible. Rewriting `ctx.args` in place is honoured:
the handler sees the rewritten table, so a middleware can redact or clamp
arguments rather than only allowing or refusing.

Answering late is fine. `respond` may be called long after the middleware
returns, which is what makes an interactive permission prompt possible: hold
the continuation, ask the user, then allow or refuse. This works for async
tools too, and a refusal short-circuits before the tool ever starts.

A throw becomes the tool's error result, not a protocol error, so a broken
middleware fails the call it was inspecting instead of the session.

Chain order is registration order, first registered outermost.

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
