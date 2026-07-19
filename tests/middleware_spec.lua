-- Call-time middleware: M.use(fn) inserts a wrapper around every tools/call,
-- whoever registered the tool. This is what lets a host plugin mediate tools
-- it does not own (weave gating clankbox's own exec_lua, say) without the
-- tool author opting in.

local mcp = require("clankbox")

local function call_req(id, name, arguments)
  return {
    jsonrpc = "2.0",
    id = id,
    method = "tools/call",
    params = { name = name, arguments = arguments },
  }
end

describe("middleware", function()
  before_each(function()
    mcp._reset()
  end)

  it("sees the call and passes through with next()", function()
    local seen
    mcp.register_tool("echo", {
      handler = function(args)
        return "ran:" .. tostring(args.x)
      end,
    })
    mcp.use(function(ctx, _respond, next)
      seen = { name = ctx.name, x = ctx.args.x }
      next()
    end)

    local res = mcp.handle(call_req(1, "echo", { x = 3 }))
    assert.same({ name = "echo", x = 3 }, seen)
    assert.equal("ran:3", res.result.content[1].text)
    assert.is_false(res.result.isError)
  end)

  it("short-circuits with respond, leaving the handler unrun", function()
    local ran = false
    mcp.register_tool("echo", {
      handler = function()
        ran = true
        return "ran"
      end,
    })
    mcp.use(function(_ctx, respond, _next)
      respond({ content = { { type = "text", text = "denied" } }, isError = true })
    end)

    local res = mcp.handle(call_req(1, "echo", {}))
    assert.is_false(ran)
    assert.equal("denied", res.result.content[1].text)
    assert.is_true(res.result.isError)
  end)

  it("can rewrite ctx.args before the handler sees them", function()
    mcp.register_tool("echo", {
      handler = function(args)
        return "ran:" .. tostring(args.x)
      end,
    })
    mcp.use(function(ctx, _respond, next)
      ctx.args.x = "redacted"
      next()
    end)

    local res = mcp.handle(call_req(1, "echo", { x = "secret" }))
    assert.equal("ran:redacted", res.result.content[1].text)
  end)

  it("runs in registration order, first registered outermost", function()
    local order = {}
    mcp.register_tool("echo", {
      handler = function()
        order[#order + 1] = "handler"
        return "ok"
      end,
    })
    mcp.use(function(_ctx, _respond, next)
      order[#order + 1] = "first:in"
      next()
      order[#order + 1] = "first:out"
    end)
    mcp.use(function(_ctx, _respond, next)
      order[#order + 1] = "second:in"
      next()
    end)

    mcp.handle(call_req(1, "echo", {}))
    assert.same({ "first:in", "second:in", "handler", "first:out" }, order)
  end)

  it("wraps async tools without collapsing them to sync", function()
    local finish
    mcp.register_tool("slow", {
      async = true,
      handler = function(_args, respond)
        finish = function()
          respond("done")
        end
      end,
    })
    mcp.use(function(_ctx, _respond, next)
      next()
    end)

    local got
    local ret = mcp.handle(call_req(1, "slow", {}), {
      respond = function(res)
        got = res
      end,
    })
    assert.is_nil(ret)
    assert.is_nil(got)

    finish()
    assert.equal("done", got.result.content[1].text)
  end)

  it("can deny an async tool before it ever starts", function()
    local started = false
    mcp.register_tool("slow", {
      async = true,
      handler = function()
        started = true
      end,
    })
    mcp.use(function(_ctx, respond, _next)
      respond({ content = { { type = "text", text = "no" } }, isError = true })
    end)

    local res = mcp.handle(call_req(1, "slow", {}))
    assert.is_false(started)
    assert.is_true(res.result.isError)
  end)

  it("turns a throwing middleware into a tool error, not a protocol error", function()
    mcp.register_tool("echo", {
      handler = function()
        return "ok"
      end,
    })
    mcp.use(function()
      error("middleware blew up")
    end)

    local res = mcp.handle(call_req(1, "echo", {}))
    assert.is_true(res.result.isError)
    assert.truthy(res.result.content[1].text:find("middleware blew up", 1, true))
  end)

  it("is cleared by _reset", function()
    mcp.register_tool("echo", {
      handler = function()
        return "ok"
      end,
    })
    mcp.use(function(_ctx, respond, _next)
      respond("intercepted")
    end)
    mcp._reset()

    mcp.register_tool("echo", {
      handler = function()
        return "ok"
      end,
    })
    local res = mcp.handle(call_req(1, "echo", {}))
    assert.equal("ok", res.result.content[1].text)
  end)
end)
