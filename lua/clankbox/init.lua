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
---@field handler fun(args: table): (string|table) returns text, or a full MCP result table

---@type table<string, ClankboxTool>
local tools = {}

--- Register a tool. The handler receives the decoded `arguments` table and
--- returns either a plain string (wrapped as text content) or a complete MCP
--- result table ({ content = {...}, isError = bool, structuredContent = ... }).
--- Feature plugins call this (directly or via their own register_into) to
--- contribute tools; re-registering a name replaces the previous def.
---@param name string
---@param def ClankboxTool
function M.register_tool(name, def)
  assert(type(name) == "string" and name ~= "", "tool name must be a non-empty string")
  assert(type(def.handler) == "function", "tool '" .. name .. "' needs a handler function")
  tools[name] = def
end

-- test hook: the registry is module-persistent; specs restore a clean slate
function M._reset()
  tools = {}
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

local methods = {}

function methods.initialize(_params)
  -- Spec: echo the same protocolVersion if we support it; otherwise return
  -- ours. We only implement one, so always advertise it.
  return {
    protocolVersion = PROTOCOL_VERSION,
    capabilities = {
      -- listChanged=false: our tool set is static per session.
      tools = { listChanged = false },
    },
    serverInfo = SERVER_INFO,
  }
end

function methods.ping(_params)
  return vim.empty_dict()
end

methods["tools/list"] = function(_params)
  local list = {}
  for name, def in pairs(tools) do
    table.insert(list, {
      name = name,
      description = def.description or "",
      -- inputSchema is REQUIRED by spec; default to an open object schema.
      inputSchema = def.inputSchema or { type = "object", properties = vim.empty_dict() },
    })
  end
  table.sort(list, function(a, b)
    return a.name < b.name
  end)
  return { tools = list }
end

methods["tools/call"] = function(params)
  params = params or {}
  local def = tools[params.name]
  if not def then
    -- Unknown tool -> protocol error per spec (-32602 invalid params).
    return nil, { code = -32602, message = "Unknown tool: " .. tostring(params.name) }
  end
  local ok, ret = pcall(def.handler, params.arguments or {})
  return to_tool_result(ok, ret)
end

--- Handle one decoded JSON-RPC request from the shim.
--- Returns a decoded response table, or nil for notifications (no reply).
---@param req table
---@return table|nil
function M.handle(req)
  if type(req) ~= "table" or req.jsonrpc ~= "2.0" then
    return rpc_error(req and req.id, -32600, "Invalid Request")
  end

  local handler = methods[req.method]

  -- Notifications have no id and expect no response (e.g.
  -- notifications/initialized, notifications/cancelled).
  if req.id == nil then
    if handler then
      pcall(handler, req.params)
    end
    return nil
  end

  if not handler then
    return rpc_error(req.id, -32601, "Method not found: " .. tostring(req.method))
  end

  local ok, result, proto_err = pcall(handler, req.params)
  if not ok then
    return rpc_error(req.id, -32603, "Internal error: " .. tostring(result))
  end
  if proto_err then
    return rpc_error(req.id, proto_err.code, proto_err.message, proto_err.data)
  end
  return rpc_result(req.id, result)
end

return M
