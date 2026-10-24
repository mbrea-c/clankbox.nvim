-- The broker socket, both halves:
--  * in-process uv clients against a listener — scoping, async push (no
--    polling), parse errors, per-connection isolation, close semantics;
--  * a REAL `nvim -l shim.lua` child in CLANKBOX_SOCKET (byte pump) mode,
--    with NO $NVIM in its environment — proving the sandbox-facing transport
--    never needs nvim's RPC socket.

local mcp = require("clankbox")
local broker = require("clankbox.broker")

local uv = vim.uv

-- An in-process client: connects to `path`, decodes newline-delimited
-- response frames into `frames`.
local function connect(path, frames)
  local sock = uv.new_pipe(false)
  local connected, cerr = false, nil
  sock:connect(path, function(err)
    cerr = err
    connected = true
  end)
  vim.wait(2000, function()
    return connected
  end, 10)
  assert.is_nil(cerr)
  local partial = ""
  sock:read_start(function(err, chunk)
    if err or chunk == nil then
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
        frames[#frames + 1] = vim.json.decode(line)
      end
    end
  end)
  return sock
end

local function send(sock, frame)
  sock:write((type(frame) == "string" and frame or vim.json.encode(frame)) .. "\n")
end

local function wait_frames(frames, n)
  vim.wait(5000, function()
    return #frames >= n
  end, 10)
  assert.equal(n, #frames)
end

describe("broker", function()
  before_each(function()
    mcp._reset()
  end)
  after_each(function()
    mcp._reset()
  end)

  it("binds authenticated callers independently of arguments and retains async context", function()
    local callers, pending = { a = { session = "A" }, b = { session = "B" } }, {}
    mcp.register_tool("identity", {
      async = true,
      handler = function(args, respond, ctx)
        pending[ctx.caller.session] = function()
          respond(ctx.caller.session .. ":" .. args.claim)
        end
      end,
    })
    local listener = broker.listen({
      authenticate = function(token)
        return callers[token]
      end,
    })
    local af, bf = {}, {}
    local a, b = connect(listener.path, af), connect(listener.path, bf)
    send(a, "CLANKBOX_AUTH a")
    send(b, "CLANKBOX_AUTH b")
    local frame = {
      jsonrpc = "2.0",
      id = 1,
      method = "tools/call",
      params = { name = "identity", arguments = { claim = "B", caller = { session = "B" } } },
    }
    send(a, frame)
    send(b, frame)
    vim.wait(2000, function()
      return pending.A and pending.B
    end, 10)
    assert.is_not_nil(pending.A)
    assert.is_not_nil(pending.B)
    pending.B()
    pending.A()
    wait_frames(af, 1)
    wait_frames(bf, 1)
    assert.equal("A:B", af[1].result.content[1].text)
    assert.equal("B:B", bf[1].result.content[1].text)
    a:close()
    b:close()
    listener:close()
  end)

  it("fails closed for missing, forged and revoked transport credentials", function()
    local calls, valid = 0, true
    mcp.register_tool("sensitive", {
      handler = function()
        calls = calls + 1
        return "secret"
      end,
    })
    local listener = broker.listen({
      authenticate = function(token)
        if valid and token == "valid" then
          return { session = "A" }
        end
      end,
    })
    local frame = {
      jsonrpc = "2.0",
      id = 1,
      method = "tools/call",
      params = { name = "sensitive", arguments = { token = "valid" } },
    }
    for _, auth in ipairs({ "", "CLANKBOX_AUTH forged" }) do
      local frames = {}
      local sock = connect(listener.path, frames)
      if auth ~= "" then
        send(sock, auth)
      end
      send(sock, frame)
      wait_frames(frames, 1)
      assert.equal(-32001, frames[1].error.code)
      assert.equal(0, calls)
      sock:close()
    end
    local frames = {}
    local sock = connect(listener.path, frames)
    send(sock, "CLANKBOX_AUTH valid")
    send(sock, frame)
    wait_frames(frames, 1)
    assert.equal(1, calls)
    valid = false
    send(sock, frame)
    wait_frames(frames, 2)
    assert.equal(-32001, frames[2].error.code)
    assert.equal(1, calls)
    sock:close()
    listener:close()
  end)

  it("requires a transport preface even if an authenticator accepts nil", function()
    local checked = false
    local listener = broker.listen({
      authenticate = function()
        checked = true
        return { session = "A" }
      end,
    })
    local frames = {}
    local sock = connect(listener.path, frames)
    send(sock, { jsonrpc = "2.0", id = 1, method = "initialize", params = vim.empty_dict() })
    wait_frames(frames, 1)
    assert.equal(-32001, frames[1].error.code)
    assert.is_false(checked)
    sock:close()
    listener:close()
  end)

  it("serves initialize and tool calls over its own socket", function()
    mcp.register_tool("probe", {
      handler = function(args)
        return "probe:" .. tostring(args.x)
      end,
    })
    local listener = broker.listen()
    local frames = {}
    local sock = connect(listener.path, frames)

    send(sock, { jsonrpc = "2.0", id = 1, method = "initialize", params = vim.empty_dict() })
    send(sock, { jsonrpc = "2.0", method = "notifications/initialized" })
    send(sock, { jsonrpc = "2.0", id = 2, method = "tools/call", params = { name = "probe", arguments = { x = 7 } } })

    wait_frames(frames, 2) -- the notification produced nothing
    assert.equal("clankbox", frames[1].result.serverInfo.name)
    assert.equal("probe:7", frames[2].result.content[1].text)

    sock:close()
    listener:close()
  end)

  it("a scoped listener hides out-of-scope tools completely", function()
    mcp.register_tool("public_tool", {
      handler = function()
        return "public"
      end,
    })
    mcp.register_tool("private_tool", {
      handler = function()
        return "private"
      end,
    })
    local listener = broker.listen({ tools = { "public_tool" } })
    local frames = {}
    local sock = connect(listener.path, frames)

    send(sock, { jsonrpc = "2.0", id = 1, method = "tools/list", params = vim.empty_dict() })
    wait_frames(frames, 1)
    assert.equal(1, #frames[1].result.tools)
    assert.equal("public_tool", frames[1].result.tools[1].name)

    -- calling out of scope answers EXACTLY like a tool that does not exist:
    -- a scoped client must not be able to probe the wider registry
    send(sock, {
      jsonrpc = "2.0",
      id = 2,
      method = "tools/call",
      params = { name = "private_tool", arguments = vim.empty_dict() },
    })
    send(sock, {
      jsonrpc = "2.0",
      id = 3,
      method = "tools/call",
      params = { name = "no_such_tool", arguments = vim.empty_dict() },
    })
    wait_frames(frames, 3)
    assert.equal(-32602, frames[2].error.code)
    assert.equal(-32602, frames[3].error.code)
    assert.equal("Unknown tool: private_tool", frames[2].error.message)

    -- in-scope still works
    send(sock, {
      jsonrpc = "2.0",
      id = 4,
      method = "tools/call",
      params = { name = "public_tool", arguments = vim.empty_dict() },
    })
    wait_frames(frames, 4)
    assert.equal("public", frames[4].result.content[1].text)

    sock:close()
    listener:close()
  end)

  it("pushes async completions directly, no polling, interleaved with sync calls", function()
    local finish
    mcp.register_tool("slow_async", {
      async = true,
      handler = function(_args, respond)
        finish = respond
      end,
    })
    mcp.register_tool("quick", {
      handler = function()
        return "quick!"
      end,
    })
    local listener = broker.listen()
    local frames = {}
    local sock = connect(listener.path, frames)

    send(
      sock,
      { jsonrpc = "2.0", id = 1, method = "tools/call", params = { name = "slow_async", arguments = vim.empty_dict() } }
    )
    send(
      sock,
      { jsonrpc = "2.0", id = 2, method = "tools/call", params = { name = "quick", arguments = vim.empty_dict() } }
    )

    -- the sync call answers while the async one is open
    wait_frames(frames, 1)
    assert.equal(2, frames[1].id)
    assert.is_not_nil(finish)

    -- completion arrives with no request in flight: a pure server push
    finish("finally")
    wait_frames(frames, 2)
    assert.equal(1, frames[2].id)
    assert.equal("finally", frames[2].result.content[1].text)

    sock:close()
    listener:close()
  end)

  it("answers garbage with a parse error and keeps serving", function()
    mcp.register_tool("probe", {
      handler = function()
        return "ok"
      end,
    })
    local listener = broker.listen()
    local frames = {}
    local sock = connect(listener.path, frames)

    send(sock, "this is not json")
    wait_frames(frames, 1)
    assert.equal(-32700, frames[1].error.code)

    send(
      sock,
      { jsonrpc = "2.0", id = 2, method = "tools/call", params = { name = "probe", arguments = vim.empty_dict() } }
    )
    wait_frames(frames, 2)
    assert.equal("ok", frames[2].result.content[1].text)

    sock:close()
    listener:close()
  end)

  it("keeps concurrent connections isolated (frames split mid-line)", function()
    mcp.register_tool("echo", {
      handler = function(args)
        return "echo:" .. tostring(args.who)
      end,
    })
    local listener = broker.listen()
    local a_frames, b_frames = {}, {}
    local a = connect(listener.path, a_frames)
    local b = connect(listener.path, b_frames)

    -- interleave: half a frame from a, a whole frame from b, the rest from a
    local a_line = vim.json.encode({
      jsonrpc = "2.0",
      id = 1,
      method = "tools/call",
      params = { name = "echo", arguments = { who = "a" } },
    }) .. "\n"
    a:write(a_line:sub(1, 20))
    send(b, { jsonrpc = "2.0", id = 1, method = "tools/call", params = { name = "echo", arguments = { who = "b" } } })
    wait_frames(b_frames, 1)
    a:write(a_line:sub(21))
    wait_frames(a_frames, 1)

    assert.equal("echo:a", a_frames[1].result.content[1].text)
    assert.equal("echo:b", b_frames[1].result.content[1].text)

    a:close()
    b:close()
    listener:close()
  end)

  it("creates the socket owner-only and unlinks it on close", function()
    local listener = broker.listen()
    local stat = uv.fs_stat(listener.path)
    assert.is_not_nil(stat)
    -- 0600: the socket is un-gated reach into the registry
    assert.equal(384, require("bit").band(stat.mode, 511))

    listener:close()
    assert.is_nil(uv.fs_stat(listener.path))
    -- idempotent
    listener:close()
  end)

  it("relays through a REAL shim child in broker mode, without $NVIM", function()
    mcp.register_tool("shim_probe", {
      handler = function(args)
        return "probe:" .. tostring(args.x)
      end,
    })
    local finish
    mcp.register_tool("slow_async", {
      async = true,
      handler = function(_args, respond)
        finish = respond
      end,
    })
    local listener = broker.listen({
      tools = { "shim_probe", "slow_async" },
      authenticate = function(token)
        if token == "shim-credential" then
          return { session = "shim-session" }
        end
      end,
    })

    local frames, partial = {}, ""
    local job = vim.fn.jobstart({ vim.v.progpath, "-l", "shim.lua" }, {
      -- CLANKBOX_SOCKET only: broker mode must never need $NVIM. An empty
      -- NVIM proves the byte pump does not fall back to the rpc path.
      env = { CLANKBOX_SOCKET = listener.path, CLANKBOX_AUTH_TOKEN = "shim-credential", NVIM = "" },
      on_stdout = function(_, data)
        data[1] = partial .. data[1]
        partial = table.remove(data)
        for _, line in ipairs(data) do
          if line ~= "" then
            frames[#frames + 1] = vim.json.decode(line)
          end
        end
      end,
    })
    assert.is_true(job > 0)

    local function jsend(frame)
      vim.fn.chansend(job, vim.json.encode(frame) .. "\n")
    end

    jsend({ jsonrpc = "2.0", id = 1, method = "initialize", params = vim.empty_dict() })
    jsend({ jsonrpc = "2.0", id = 2, method = "tools/call", params = { name = "shim_probe", arguments = { x = 7 } } })
    wait_frames(frames, 2)
    assert.equal("clankbox", frames[1].result.serverInfo.name)
    assert.equal("probe:7", frames[2].result.content[1].text)

    -- async completion arrives as a push through the pump
    jsend({
      jsonrpc = "2.0",
      id = 3,
      method = "tools/call",
      params = { name = "slow_async", arguments = vim.empty_dict() },
    })
    vim.wait(5000, function()
      return finish ~= nil
    end, 10)
    finish("finally")
    wait_frames(frames, 3)
    assert.equal(3, frames[3].id)
    assert.equal("finally", frames[3].result.content[1].text)

    -- closing stdin is the spec's shutdown signal; the pump must exit cleanly
    vim.fn.chanclose(job, "stdin")
    local status = vim.fn.jobwait({ job }, 4000)[1]
    assert.equal(0, status)
    listener:close()
  end)
end)
