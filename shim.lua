-- clankbox stdio shim. Run as: nvim -l shim.lua
--
-- The MCP client launches this as its server subprocess. It connects to the
-- *parent* nvim over $NVIM (inherited by any process spawned from that nvim's
-- :terminal) and relays each JSON-RPC frame to clankbox.shim_handle() running
-- there. It deliberately contains NO protocol logic and NO tool definitions.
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
