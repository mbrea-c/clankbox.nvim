-- clankbox stdio shim. Run as: nvim -l shim.lua
--
-- The MCP client launches this as its server subprocess. Two transports back
-- to the parent nvim, chosen by environment:
--
--   $CLANKBOX_SOCKET  broker mode: a pure byte pump to a clankbox.broker
--                     unix socket (scoped MCP only; sandbox-safe).
--   $NVIM             legacy mode: relays each JSON-RPC frame to
--                     clankbox.shim_handle() over nvim's own RPC socket
--                     (full editor access; trusted clients only).
--
-- It deliberately contains NO protocol logic and NO tool definitions.
--
-- Async tools mean a response may become ready long after its request frame:
-- the parent cannot initiate rpc toward a server-accepted channel, so the
-- parent queues late responses per shim and this loop POLLS shim_poll while
-- any call is pending. stdin is read via a uv pipe and the loop pumps with
-- vim.wait, so requests keep flowing while async calls are open.
--
-- Spec invariants (modelcontextprotocol.io 2025-06-18):
--  * stdio frames are newline-delimited, UTF-8, no embedded newlines.
--  * stdout carries ONLY MCP messages; logging goes to stderr.

local function log(msg)
  io.stderr:write("[clankbox shim] " .. msg .. "\n")
end

-- Broker mode: with $CLANKBOX_SOCKET set, the parent nvim runs a
-- clankbox.broker listener speaking newline-delimited MCP directly, and this
-- shim degenerates to a pure byte pump (stdin -> socket, socket -> stdout).
-- No RPC, no polling, no protocol logic — which is the point: this is the
-- only transport safe to hand a sandboxed agent, because the socket exposes
-- nothing but the broker's scoped MCP surface (where $NVIM exposes
-- nvim_exec_lua, i.e. the whole editor).
local broker_path = vim.env.CLANKBOX_SOCKET
if broker_path and broker_path ~= "" then
  local sock = vim.uv.new_pipe(false)
  local connect_err = nil
  local connected = false
  sock:connect(broker_path, function(err)
    connect_err = err
    connected = true
  end)
  vim.wait(4000, function()
    return connected
  end, 10)
  if not connected or connect_err then
    log("failed to connect to broker at " .. broker_path .. ": " .. tostring(connect_err or "timeout"))
    os.exit(1)
  end

  -- Optional transport credential. This fixed preface is not MCP: the broker
  -- binds the connection before seeing any client-controlled protocol frames.
  local token = vim.env.CLANKBOX_AUTH_TOKEN
  if token and token ~= "" then
    if token:find("[\r\n]") then
      log("invalid broker credential")
      os.exit(1)
    end
    sock:write("CLANKBOX_AUTH " .. token .. "\n")
  end

  -- Both directions buffer in uv callbacks and drain on the main loop; the
  -- byte stream is passed through untouched, so MCP framing survives as-is.
  local out, sock_eof, stdin_eof = {}, false, false
  sock:read_start(function(err, chunk)
    if err or chunk == nil then
      sock_eof = true
      return
    end
    out[#out + 1] = chunk
  end)
  local stdin = vim.uv.new_pipe()
  stdin:open(0)
  stdin:read_start(function(err, chunk)
    if err or chunk == nil then
      stdin_eof = true
      return
    end
    sock:write(chunk)
  end)

  local function drain()
    local n = #out
    for i = 1, n do
      io.write(out[i])
      out[i] = nil
    end
    if n > 0 then
      io.flush()
    end
  end

  while true do
    vim.wait(250, function()
      return #out > 0 or sock_eof or stdin_eof
    end, 10)
    drain()
    -- stdin closed is the spec's shutdown signal; broker gone means there is
    -- nothing left to relay either way.
    if sock_eof or stdin_eof then
      break
    end
  end
  drain()
  stdin:read_stop()
  stdin:close()
  if not sock:is_closing() then
    sock:close()
  end
  os.exit(0)
end

local socket = vim.env.NVIM
if not socket or socket == "" then
  log("$NVIM is not set; this shim must be launched from within a Neovim :terminal")
  os.exit(1)
end

local ok, chan = pcall(vim.fn.sockconnect, "pipe", socket, { rpc = true })
if not ok or not chan or chan == 0 then
  log("failed to connect to parent nvim at " .. socket .. ": " .. tostring(chan))
  os.exit(1)
end

-- Identifies this shim's response queue in the parent; unique per process so
-- several agents' shims never share state.
local sid = ("shim-%d-%d"):format(vim.uv.os_getpid(), vim.uv.hrtime())

-- Non-blocking stdin: chunks may split mid-line, reassemble on newlines.
local queue, eof, partial = {}, false, ""
local stdin = vim.uv.new_pipe()
stdin:open(0)
stdin:read_start(function(err, chunk)
  if err or chunk == nil then
    eof = true
    return
  end
  partial = partial .. chunk
  while true do
    local nl = partial:find("\n", 1, true)
    if not nl then
      break
    end
    local line = partial:sub(1, nl - 1)
    partial = partial:sub(nl + 1)
    if line ~= "" then
      queue[#queue + 1] = line
    end
  end
end)

local function write_frames(frames)
  for _, line in ipairs(frames) do
    io.write(line .. "\n")
  end
  if #frames > 0 then
    io.flush()
  end
end

-- The RPC itself failed (parent gone, lua error escaped). Emit a generic
-- JSON-RPC error so the client isn't left hanging on a pending id.
local function bridge_error(raw, err)
  log("rpcrequest failed: " .. tostring(err))
  local id = nil
  local pok, parsed = pcall(vim.json.decode, raw)
  if pok and type(parsed) == "table" then
    id = parsed.id
  end
  write_frames({
    vim.json.encode({
      jsonrpc = "2.0",
      id = id,
      error = { code = -32603, message = "clankbox bridge error: " .. tostring(err) },
    }),
  })
end

local pending = 0

while true do
  -- Wake on input/EOF; while async calls are pending, wake at least every
  -- 50ms to poll for their completions. Idle otherwise: 250ms heartbeats.
  vim.wait(pending > 0 and 50 or 250, function()
    return #queue > 0 or eof
  end, 10)

  while #queue > 0 do
    local line = table.remove(queue, 1)
    local rok, res =
      pcall(vim.rpcrequest, chan, "nvim_exec_lua", [[return require("clankbox").shim_handle(...)]], { sid, line })
    if rok then
      write_frames(res.out)
      pending = res.pending
    else
      bridge_error(line, res)
    end
  end

  if pending > 0 then
    local rok, res =
      pcall(vim.rpcrequest, chan, "nvim_exec_lua", [[return require("clankbox").shim_poll(...)]], { sid })
    if rok then
      write_frames(res.out)
      pending = res.pending
    else
      log("poll failed: " .. tostring(res))
    end
  end

  -- stdin closed: the spec's shutdown signal, even with calls still pending
  if eof and #queue == 0 then
    break
  end
end

-- Fire-and-forget: a blocking request here can deadlock against a parent
-- that is not serving rpc right now (e.g. sitting in jobwait on US).
pcall(vim.rpcnotify, chan, "nvim_exec_lua", [[require("clankbox").shim_close(...)]], { sid })

-- Open handles (the stdin pipe, the rpc channel) keep the process alive past
-- the end of the script; close them so `nvim -l` can exit.
stdin:read_stop()
stdin:close()
pcall(vim.fn.chanclose, chan)
