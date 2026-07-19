-- Async tools: def.async = true, handler(args, respond) with respond callable
-- after the handler returns. Hosts that serve async tools pass opts.respond to
-- handle(); the shim-facing shim_handle/shim_poll surface queues late
-- responses per shim so the stdio loop can poll instead of blocking nvim.

local mcp = require("clankbox")

local function call_req(id, name, arguments)
  return {
    jsonrpc = "2.0",
    id = id,
    method = "tools/call",
    params = { name = name, arguments = arguments },
  }
end

describe("async tools", function()
  before_each(function()
    mcp._reset()
  end)

  it("delivers the response through opts.respond after the handler returns", function()
    local finish
    mcp.register_tool("slow", {
      async = true,
      handler = function(args, respond)
        finish = function()
          respond("done:" .. tostring(args.x))
        end
      end,
    })

    local got
    local ret = mcp.handle(call_req(1, "slow", { x = 7 }), {
      respond = function(res)
        got = res
      end,
    })
    assert.is_nil(ret) -- nothing delivered synchronously
    assert.is_nil(got)

    finish()
    assert.equal(1, got.id)
    assert.equal("done:7", got.result.content[1].text)
    assert.is_false(got.result.isError)
  end)

  it("sync methods deliver through opts.respond immediately", function()
    local got
    mcp.handle({ jsonrpc = "2.0", id = 2, method = "ping" }, {
      respond = function(res)
        got = res
      end,
    })
    assert.same({}, got.result)
  end)

  it("an async handler may respond before returning", function()
    mcp.register_tool("instant", {
      async = true,
      handler = function(_args, respond)
        respond("now")
      end,
    })
    local got
    mcp.handle(call_req(3, "instant"), {
      respond = function(res)
        got = res
      end,
    })
    assert.equal("now", got.result.content[1].text)
  end)

  it("a throw before responding becomes the tool error", function()
    mcp.register_tool("boom", {
      async = true,
      handler = function()
        error("kaput", 0)
      end,
    })
    local got
    mcp.handle(call_req(4, "boom"), {
      respond = function(res)
        got = res
      end,
    })
    assert.is_true(got.result.isError)
    assert.equal("Tool error: kaput", got.result.content[1].text)
  end)

  it("only the first respond wins; later calls and post-respond throws are dropped", function()
    mcp.register_tool("twice", {
      async = true,
      handler = function(_args, respond)
        respond("first")
        respond("second")
        error("after the fact")
      end,
    })
    local deliveries = {}
    mcp.handle(call_req(5, "twice"), {
      respond = function(res)
        deliveries[#deliveries + 1] = res
      end,
    })
    assert.equal(1, #deliveries)
    assert.equal("first", deliveries[1].result.content[1].text)
    assert.is_false(deliveries[1].result.isError)
  end)
end)

describe("shim surface", function()
  before_each(function()
    mcp._reset()
  end)

  local function encode(frame)
    return vim.json.encode(frame)
  end

  it("returns sync responses inline with no pending count", function()
    mcp.register_tool("quick", {
      handler = function()
        return "quick!"
      end,
    })
    local res = mcp.shim_handle("s1", encode(call_req(1, "quick")))
    assert.equal(0, res.pending)
    assert.equal(1, #res.out)
    local frame = vim.json.decode(res.out[1])
    assert.equal("quick!", frame.result.content[1].text)
  end)

  it("queues async responses for shim_poll and tracks pending", function()
    local finish
    mcp.register_tool("slow", {
      async = true,
      handler = function(_args, respond)
        finish = respond
      end,
    })

    local res = mcp.shim_handle("s1", encode(call_req(2, "slow")))
    assert.equal(1, res.pending)
    assert.equal(0, #res.out)

    -- nothing ready yet
    res = mcp.shim_poll("s1")
    assert.equal(1, res.pending)
    assert.equal(0, #res.out)

    finish("finally")
    res = mcp.shim_poll("s1")
    assert.equal(0, res.pending)
    assert.equal(1, #res.out)
    local frame = vim.json.decode(res.out[1])
    assert.equal(2, frame.id)
    assert.equal("finally", frame.result.content[1].text)
  end)

  it("notifications produce no frame and no pending", function()
    local res = mcp.shim_handle("s1", encode({ jsonrpc = "2.0", method = "notifications/initialized" }))
    assert.equal(0, res.pending)
    assert.equal(0, #res.out)
  end)

  it("unparseable frames yield a -32700 response", function()
    local res = mcp.shim_handle("s1", "{nope")
    assert.equal(1, #res.out)
    local frame = vim.json.decode(res.out[1])
    assert.equal(-32700, frame.error.code)
  end)

  it("keeps per-shim queues separate", function()
    local finish
    mcp.register_tool("slow", {
      async = true,
      handler = function(_args, respond)
        finish = respond
      end,
    })
    mcp.shim_handle("a", encode(call_req(1, "slow")))
    finish("for a")

    local res_b = mcp.shim_poll("b")
    assert.equal(0, res_b.pending)
    assert.equal(0, #res_b.out)

    local res_a = mcp.shim_poll("a")
    assert.equal(0, res_a.pending)
    assert.equal(1, #res_a.out)
  end)

  it("a late respond after shim_close is dropped without error", function()
    local finish
    mcp.register_tool("slow", {
      async = true,
      handler = function(_args, respond)
        finish = respond
      end,
    })
    mcp.shim_handle("gone", encode(call_req(1, "slow")))
    mcp.shim_close("gone")
    finish("into the void")
    local res = mcp.shim_poll("gone")
    assert.equal(0, res.pending)
    assert.equal(0, #res.out)
  end)
end)
