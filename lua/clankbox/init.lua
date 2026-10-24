-- clankbox: a minimal MCP server hosted inside the running nvim.
--
-- Architecture: a dumb stdio shim (`nvim -l shim.lua`, spawned by the MCP
-- client) forwards every JSON-RPC frame here via `nvim_exec_lua`. ALL protocol
-- logic and tool execution lives in this module, in the user's live nvim, so
-- tools see real buffers/cursor/diagnostics. The shim holds no tool defs.
--
-- The shim hands us a decoded request table and expects a decoded response
-- table back (it does the JSON on the wire). Returning nil means "no response"
-- (notifications), which the shim must not write.

local M = {}

-- MCP protocol version we implement (spec 2025-06-18, verified against
-- modelcontextprotocol.io). If a client requests a version we don't know, the
-- spec says respond with one we do support rather than erroring.
local PROTOCOL_VERSION = "2025-06-18"

local SERVER_INFO = {
  name = "clankbox",
  version = "0.1.0",
}

---@class ClankboxTool
---@field description? string
---@field inputSchema? table JSON Schema; defaults to an empty object schema
---@field async? boolean handler takes (args, respond, ctx) and owes exactly one respond(ret), possibly after returning
---@field handler fun(args: table, respond?: fun(ret: string|table)): (string|table)? sync: returns text or a full MCP result table; async: delivers through respond

---@type table<string, ClankboxTool>
local tools = {}

---@class ClankboxCallCtx
---@field name string the tool being called
---@field args table the decoded arguments; a middleware may rewrite these in place
---@field def ClankboxTool the registered def

---@alias ClankboxMiddleware fun(ctx: ClankboxCallCtx, respond: fun(ret: string|table), next: fun())

---@type ClankboxMiddleware[]
local middleware = {}

--- Insert a wrapper around every tools/call, whoever registered the tool.
--- This is the seam for mediating tools you do not own: a host plugin can
--- gate, audit, or rewrite calls to another plugin's tools (or to clankbox's
--- own built-ins) without the tool author opting in.
---
--- The middleware is handed the call context and two continuations, and owes
--- exactly one of them:
---   next()        — continue to the next middleware, and finally the handler.
---   respond(ret)  — answer now; the handler never runs. Same return shape as
---                   a tool handler (text, or a full MCP result table).
--- Answering late is fine — respond may be called after the middleware
--- returns, which is what makes an interactive permission prompt possible.
--- A throw becomes the tool's error result, exactly like a handler throw.
---
--- Chain order is registration order, first registered outermost.
---@param fn ClankboxMiddleware
function M.use(fn)
  assert(type(fn) == "function", "middleware must be a function")
  middleware[#middleware + 1] = fn
end

--- Register a tool. A sync handler receives the decoded `arguments` table and
--- returns either a plain string (wrapped as text content) or a complete MCP
--- result table ({ content = {...}, isError = bool, structuredContent = ... }).
--- With `async = true` the handler receives (args, respond, ctx) instead and must
--- call respond(ret) exactly once — later is fine, but always from the main
--- loop (vim.schedule from uv callbacks), never from a fast event context.
--- Feature plugins call this (directly or via their own register_into) to
--- contribute tools; re-registering a name replaces the previous def.
---@param name string
---@param def ClankboxTool
function M.register_tool(name, def)
  assert(type(name) == "string" and name ~= "", "tool name must be a non-empty string")
  assert(type(def.handler) == "function", "tool '" .. name .. "' needs a handler function")
  tools[name] = def
end

-- test hook: registry and shim queues are module-persistent; specs restore a
-- clean slate
function M._reset()
  tools = {}
  middleware = {}
  M._reset_queues()
end

-- Built-in tools, keyed by name -> module path. Each module returns a def.
-- Registered by setup() only when enabled, so a disabled tool is never loaded.
local BUILTINS = {
  hello_world = "clankbox.tools.hello",
  exec_lua = "clankbox.tools.exec_lua",
}

--- Enable built-in tools. Optional: a server with no built-ins and only
--- plugin-registered tools is perfectly valid, so is skipping setup entirely.
--- @param opts? { tools?: table<string, boolean> } enable/disable built-in tools
function M.setup(opts)
  opts = opts or {}
  local want = opts.tools or {}
  for name, modname in pairs(BUILTINS) do
    if want[name] then
      M.register_tool(name, require(modname))
    end
  end
end

-- JSON-RPC helpers -----------------------------------------------------------

local function rpc_result(id, result)
  return { jsonrpc = "2.0", id = id, result = result }
end

local function rpc_error(id, code, message, data)
  local err = { code = code, message = message }
  if data ~= nil then
    err.data = data
  end
  return { jsonrpc = "2.0", id = id, error = err }
end

-- Normalize a handler return value into a valid MCP tool result.
local function to_tool_result(ok, ret)
  if not ok then
    -- Lua error during execution -> tool execution error (isError), not a
    -- protocol error: the call was well-formed, the tool just failed.
    return {
      content = { { type = "text", text = "Tool error: " .. tostring(ret) } },
      isError = true,
    }
  end
  if type(ret) == "table" and ret.content ~= nil then
    return ret -- handler returned a full result table
  end
  return {
    content = { { type = "text", text = type(ret) == "string" and ret or vim.inspect(ret) } },
    isError = false,
  }
end

-- Method handlers ------------------------------------------------------------
-- Continuation style: every method calls deliver(result[, proto_err]) instead
-- of returning, because tools/call on an async tool may deliver AFTER the
-- handler returns. Sync methods just deliver before returning.

-- Every method receives (params, deliver, ctx). ctx carries the transport's
-- view of the server — today just `scope`, the tool visibility predicate a
-- broker listener attaches (see clankbox.broker). The shim path passes none:
-- a shim client sees the full registry.

local methods = {}

function methods.initialize(_params, deliver)
  -- Spec: echo the same protocolVersion if we support it; otherwise return
  -- ours. We only implement one, so always advertise it.
  deliver({
    protocolVersion = PROTOCOL_VERSION,
    capabilities = {
      -- listChanged=false: our tool set is static per session.
      tools = { listChanged = false },
    },
    serverInfo = SERVER_INFO,
  })
end

function methods.ping(_params, deliver)
  deliver(vim.empty_dict())
end

-- Schema slots whose value is a JSON OBJECT keyed by name. Lua cannot tell an
-- empty table from an empty array, so a tool author writing the natural
-- `properties = {}` (any no-argument tool) puts `[]` on the wire, and a client
-- that validates the announced schema drops the tool — or refuses the whole
-- tools/list, taking every other tool down with it. Since a provider plugin
-- cannot be relied on to remember vim.empty_dict(), the host normalizes on the
-- way out. In place and idempotent: swapping an empty table for one that
-- encodes as {} changes nothing for the plugin that owns it.
local OBJECT_SLOTS = {
  properties = true,
  patternProperties = true,
  definitions = true,
  ["$defs"] = true,
}

local function normalize_schema(node)
  if type(node) ~= "table" then
    return node
  end
  for k, v in pairs(node) do
    if type(v) == "table" then
      if OBJECT_SLOTS[k] and next(v) == nil then
        node[k] = vim.empty_dict()
      else
        normalize_schema(v)
      end
    end
  end
  return node
end

methods["tools/list"] = function(_params, deliver, ctx)
  local scope = ctx and ctx.scope
  local list = {}
  for name, def in pairs(tools) do
    if scope and not scope(name) then
      goto continue
    end
    table.insert(list, {
      name = name,
      description = def.description or "",
      -- inputSchema is REQUIRED by spec; default to an open object schema.
      inputSchema = normalize_schema(def.inputSchema) or { type = "object", properties = vim.empty_dict() },
    })
    ::continue::
  end
  table.sort(list, function(a, b)
    return a.name < b.name
  end)
  deliver({ tools = list })
end

methods["tools/call"] = function(params, deliver, ctx)
  params = params or {}
  local scope = ctx and ctx.scope
  local def = tools[params.name]
  -- Out-of-scope answers with the SAME error as absent: a scoped client must
  -- not be able to probe which tools exist beyond its scope.
  if not def or (scope and not scope(params.name)) then
    -- Unknown tool -> protocol error per spec (-32602 invalid params).
    deliver(nil, { code = -32602, message = "Unknown tool: " .. tostring(params.name) })
    return
  end
  -- One settle for the whole chain: middleware and handler race to answer
  -- (a denial short-circuits, a throw anywhere fails the call), and only the
  -- first one through counts. A throw after the call has settled is dropped,
  -- matching handle()'s own guard.
  local settled = false
  local function respond(ret)
    if settled then
      return
    end
    settled = true
    deliver(to_tool_result(true, ret))
  end
  local function fail(err)
    if settled then
      return
    end
    settled = true
    deliver(to_tool_result(false, err))
  end

  --- @type ClankboxCallCtx
  local ctx = { name = params.name, args = params.arguments or {}, def = def, caller = ctx and ctx.caller }

  -- Innermost link: the tool itself. Reads ctx.args rather than the original
  -- params so a middleware's rewrite actually reaches the handler.
  local function invoke()
    if def.async then
      -- The handler owes exactly one respond(ret), now or later. A throw
      -- before responding becomes the tool error.
      local ok, err = pcall(def.handler, ctx.args, respond, ctx)
      if not ok then
        fail(err)
      end
      return
    end
    local ok, ret = pcall(def.handler, ctx.args, ctx)
    if ok then
      respond(ret)
    else
      fail(ret)
    end
  end

  -- Wrap outward, so middleware[1] ends up outermost.
  local continue = invoke
  for i = #middleware, 1, -1 do
    local mw, downstream = middleware[i], continue
    continue = function()
      local ok, err = pcall(mw, ctx, respond, downstream)
      if not ok then
        fail(err)
      end
    end
  end
  continue()
end

--- Normalize a scope spec into a predicate. nil = unscoped (full registry);
--- a list of names becomes a set lookup; a function passes through.
---@param spec? string[]|fun(name: string): boolean
---@return (fun(name: string): boolean)|nil
function M.to_scope(spec)
  if spec == nil or type(spec) == "function" then
    return spec
  end
  local set = {}
  for _, name in ipairs(spec) do
    set[name] = true
  end
  return function(name)
    return set[name] == true
  end
end

--- Handle one decoded JSON-RPC request from the shim.
---
--- Sync usage (no opts): returns a decoded response table, or nil for
--- notifications (no reply). Async tools may not have delivered by the time
--- this returns, so a host that serves async tools must pass opts.respond:
--- every response is then delivered through it instead of the return value —
--- possibly synchronously, possibly later; exactly once per request (nil for
--- notifications), always from the main loop.
---
--- opts.scope restricts which tools this request may see or call (see
--- to_scope). Scoping lives per-request rather than in the registry so one
--- registry can serve differently-trusted transports at once.
---@param req table
---@param opts? { respond?: fun(res: table|nil), scope?: string[]|fun(name: string): boolean }
---@return table|nil response (sync usage only; nil when opts.respond is given)
function M.handle(req, opts)
  local user_respond = opts and opts.respond
  local ctx = { scope = M.to_scope(opts and opts.scope), caller = opts and opts.caller }
  local sync_result = nil
  local settled = false
  local function finish(res)
    if settled then
      return
    end
    settled = true
    if user_respond then
      user_respond(res)
    else
      sync_result = res
    end
  end

  if type(req) ~= "table" or req.jsonrpc ~= "2.0" then
    finish(rpc_error(type(req) == "table" and req.id or nil, -32600, "Invalid Request"))
    return sync_result
  end

  local handler = methods[req.method]

  -- Notifications have no id and expect no response (e.g.
  -- notifications/initialized, notifications/cancelled).
  if req.id == nil then
    if handler then
      pcall(handler, req.params, function() end, ctx)
    end
    finish(nil)
    return sync_result
  end

  if not handler then
    finish(rpc_error(req.id, -32601, "Method not found: " .. tostring(req.method)))
    return sync_result
  end

  local function deliver(result, proto_err)
    if proto_err then
      finish(rpc_error(req.id, proto_err.code, proto_err.message, proto_err.data))
    else
      finish(rpc_result(req.id, result))
    end
  end

  local ok, err = pcall(handler, req.params, deliver, ctx)
  if not ok then
    finish(rpc_error(req.id, -32603, "Internal error: " .. tostring(err)))
  end
  return sync_result
end

-- Shim-facing surface --------------------------------------------------------
-- Each connected shim owns a response queue keyed by a shim-chosen id, so
-- several agents' shims on one nvim never share state. shim_handle feeds one
-- raw frame in; ready response frames come back inline, and while `pending`
-- async calls exist the shim polls shim_poll for late completions. The JSON
-- lives here (not in the shim) so wire edge cases are handled in one place.

---@type table<string, { ready: string[], pending: integer }>
local queues = {}

local function shim_queue(sid)
  local q = queues[sid]
  if not q then
    q = { ready = {}, pending = 0 }
    queues[sid] = q
  end
  return q
end

--- Handle one raw JSON-RPC frame from a shim's stdin.
---@param sid string the shim's self-chosen queue id (unique per shim process)
---@param raw string one newline-delimited frame off the wire
---@return { out: string[], pending: integer } ready frames + open async calls
function M.shim_handle(sid, raw)
  local q = shim_queue(sid)
  local dok, decoded = pcall(vim.json.decode, raw)
  if not dok then
    table.insert(q.ready, vim.json.encode(rpc_error(vim.NIL, -32700, "Parse error")))
  else
    local responded, went_async = false, false
    M.handle(decoded, {
      respond = function(res)
        responded = true
        if went_async then
          q.pending = q.pending - 1
        end
        if res ~= nil then
          table.insert(q.ready, vim.json.encode(res))
        end
      end,
    })
    if not responded then
      went_async = true
      q.pending = q.pending + 1
    end
  end
  return M.shim_poll(sid)
end

--- Drain a shim's ready responses (encoded frames, oldest first).
---@param sid string
---@return { out: string[], pending: integer }
function M.shim_poll(sid)
  local q = shim_queue(sid)
  local out = q.ready
  q.ready = {}
  return { out = out, pending = q.pending }
end

--- Forget a shim's queue (called on its shutdown); late responds for it are
--- dropped silently.
---@param sid string
function M.shim_close(sid)
  queues[sid] = nil
end

function M._reset_queues()
  queues = {}
end

return M
