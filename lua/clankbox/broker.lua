-- clankbox.broker: a unix-socket listener serving the tool registry over
-- newline-delimited MCP JSON-RPC — and NOTHING else. This is the socket a
-- host bind-mounts into an agent sandbox: unlike $NVIM (raw msgpack-RPC with
-- nvim_exec_lua = arbitrary code execution in the unsandboxed editor), every
-- frame arriving here is treated as untrusted input and can only reach the
-- MCP methods, filtered through the listener's tool scope. See
-- design-agent-sandbox-v2.md in the superproject.
--
-- Each listener carries its own scope (clankbox.to_scope), so one registry
-- serves differently-trusted transports at once: the user's own shim sees
-- everything, an agent's listener sees only the tools its host exposed.
--
-- Unlike the $NVIM shim path there is no polling and no response queue: we
-- OWN this socket, so async tool completions are written straight to the
-- client connection whenever they arrive. (The shim_poll machinery exists
-- only because nvim cannot initiate rpc toward server-accepted channels.)
--
-- Framing matches MCP stdio: one JSON object per line, UTF-8, no embedded
-- newlines. The companion transport is shim.lua's CLANKBOX_SOCKET mode, a
-- pure byte pump between the MCP client's stdio and this socket.

local core = require("clankbox")

local M = { supports_call_context = true }

local uv = vim.uv or vim.loop

local counter = 0

---@class ClankboxListener
---@field path string the socket path (bind-mount this, never $NVIM)
local Listener = {}
Listener.__index = Listener

--- Serve one raw frame from `conn` on the main loop. Responses (including
--- late async completions) go straight back over the connection; by then the
--- client may be gone, so writes are guarded rather than assumed.
local function serve(conn, line)
  if conn.rejected or conn.pipe:is_closing() then
    return
  end
  local function respond(res)
    if res == nil then -- notification: nothing to write
      return
    end
    if conn.pipe:is_closing() then
      return -- late completion for a departed client: drop silently
    end
    conn.pipe:write(vim.json.encode(res) .. "\n", function()
      if conn.rejected and not conn.pipe:is_closing() then
        conn.pipe:close()
      end
    end)
  end
  if conn.authenticate then
    if not conn.credential then
      conn.credential = line:match("^CLANKBOX_AUTH ([^\r\n]+)$")
    end
    local ok, caller = false, nil
    if conn.credential then
      ok, caller = pcall(conn.authenticate, conn.credential)
    end
    if not ok or type(caller) ~= "table" then
      conn.rejected = true
      respond({ jsonrpc = "2.0", id = vim.NIL, error = { code = -32001, message = "Authentication failed" } })
      return
    end
    conn.caller = caller
    if not conn.authenticated then
      conn.authenticated = true
      return -- transport preface, not an MCP message
    end
  end
  local dok, decoded = pcall(vim.json.decode, line)
  if not dok then
    respond({ jsonrpc = "2.0", id = vim.NIL, error = { code = -32700, message = "Parse error" } })
    return
  end
  core.handle(decoded, { respond = respond, scope = conn.scope, caller = conn.caller })
end

local function close_conn(listener, conn)
  listener._conns[conn] = nil
  if not conn.pipe:is_closing() then
    conn.pipe:close()
  end
end

--- Open a listener on a unix socket.
---
--- opts.path: socket path; default is a unique name under stdpath("run").
---   The caller owns an explicit path: any stale file there is unlinked
---   before binding (a dead listener's leftover must not block a new one).
--- opts.tools: visibility scope for every client of this listener — a list
---   of tool names or a predicate (see clankbox.to_scope). nil = the full
---   registry; an agent-facing listener should always pass one.
--- opts.authenticate: host callback mapping a transport credential to caller context.
---   nil preserves trusted legacy behavior; failures reject before protocol dispatch.
---@param opts? { path?: string, tools?: string[]|fun(name: string): boolean, authenticate?: fun(token: string): table|nil }
---@return ClankboxListener
function M.listen(opts)
  opts = opts or {}
  counter = counter + 1
  local path = opts.path or (vim.fn.stdpath("run") .. ("/clankbox-%d-%d.sock"):format(uv.os_getpid(), counter))
  local scope = core.to_scope(opts.tools)

  local server = uv.new_pipe(false)
  uv.fs_unlink(path)
  local ok, err = server:bind(path)
  if not ok then
    server:close()
    error(("clankbox.broker: cannot bind %s: %s"):format(path, tostring(err)), 0)
  end
  -- The socket carries un-gated (pre-permission-engine) reach into nvim's
  -- tool registry: owner-only, before anyone can connect.
  uv.fs_chmod(path, 384) -- 0600

  local self = setmetatable({ path = path, _server = server, _conns = {} }, Listener)

  ok, err = server:listen(16, function(lerr)
    if lerr then
      return
    end
    local pipe = uv.new_pipe(false)
    server:accept(pipe)
    local conn = { pipe = pipe, scope = scope, partial = "", authenticate = opts.authenticate }
    self._conns[conn] = true
    pipe:read_start(function(rerr, chunk)
      if rerr or chunk == nil then
        vim.schedule(function()
          close_conn(self, conn)
        end)
        return
      end
      -- uv callback = fast event context: split frames here (pure string
      -- work), run the protocol on the main loop. vim.schedule is FIFO, so
      -- per-connection frame order is preserved.
      conn.partial = conn.partial .. chunk
      while true do
        local nl = conn.partial:find("\n", 1, true)
        if not nl then
          break
        end
        local line = conn.partial:sub(1, nl - 1)
        conn.partial = conn.partial:sub(nl + 1)
        if line ~= "" then
          vim.schedule(function()
            serve(conn, line)
          end)
        end
      end
    end)
  end)
  if not ok then
    server:close()
    uv.fs_unlink(path)
    error(("clankbox.broker: cannot listen on %s: %s"):format(path, tostring(err)), 0)
  end

  return self
end

--- Stop accepting, drop every open connection, remove the socket file.
--- Idempotent. In-flight async tool calls keep running in nvim; their late
--- responses are dropped by serve()'s closed-pipe guard.
function Listener:close()
  for conn in pairs(self._conns) do
    close_conn(self, conn)
  end
  if not self._server:is_closing() then
    self._server:close()
  end
  uv.fs_unlink(self.path)
end

return M
