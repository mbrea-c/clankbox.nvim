-- The server surface: JSON-RPC dispatch, the tool registry, and the built-in
-- tools. Driven entirely through handle(), which is what the stdio shim
-- forwards; no shim process, no network.

local mcp = require("clankbox")

local next_id = 0
local function call(name, arguments)
  next_id = next_id + 1
  local res = mcp.handle({
    jsonrpc = "2.0",
    id = next_id,
    method = "tools/call",
    params = { name = name, arguments = arguments },
  })
  assert.is_nil(res.error)
  return res.result.content[1].text, res.result.isError
end

describe("mcp protocol", function()
  before_each(function()
    mcp._reset()
  end)

  it("initialize advertises the tools capability and server info", function()
    local res = mcp.handle({ jsonrpc = "2.0", id = 1, method = "initialize", params = {} })
    assert.equal("2025-06-18", res.result.protocolVersion)
    assert.equal("clankbox", res.result.serverInfo.name)
    assert.is_false(res.result.capabilities.tools.listChanged)
  end)

  it("ping returns an empty object result", function()
    local res = mcp.handle({ jsonrpc = "2.0", id = 2, method = "ping" })
    assert.same({}, res.result)
  end)

  it("rejects frames that are not jsonrpc 2.0", function()
    local res = mcp.handle({ id = 3, method = "ping" })
    assert.equal(-32600, res.error.code)
    res = mcp.handle("not even a table")
    assert.equal(-32600, res.error.code)
  end)

  it("unknown methods and tools error per spec; notifications stay silent", function()
    local res = mcp.handle({ jsonrpc = "2.0", id = 4, method = "no/such" })
    assert.equal(-32601, res.error.code)
    res = mcp.handle({ jsonrpc = "2.0", id = 5, method = "tools/call", params = { name = "nope" } })
    assert.equal(-32602, res.error.code)
    assert.is_nil(mcp.handle({ jsonrpc = "2.0", method = "notifications/initialized" }))
    -- an unknown notification is silent too, not a -32601
    assert.is_nil(mcp.handle({ jsonrpc = "2.0", method = "no/such" }))
  end)

  it("tools/list is sorted by name and defaults inputSchema to an open object", function()
    mcp.register_tool("zeta", {
      handler = function()
        return "z"
      end,
    })
    mcp.register_tool("alpha", {
      description = "first",
      inputSchema = { type = "object", properties = { x = { type = "number" } } },
      handler = function()
        return "a"
      end,
    })
    local res = mcp.handle({ jsonrpc = "2.0", id = 6, method = "tools/list" })
    assert.equal(2, #res.result.tools)
    assert.equal("alpha", res.result.tools[1].name)
    assert.equal("zeta", res.result.tools[2].name)
    assert.equal("first", res.result.tools[1].description)
    -- zeta declared no schema: the spec requires one, so an open object
    assert.equal("object", res.result.tools[2].inputSchema.type)
    assert.same({}, res.result.tools[2].inputSchema.properties)
  end)

  it("normalizes empty object slots so they encode as {} and not []", function()
    -- The classic Lua/JSON ambiguity: a plugin writes the natural
    -- `properties = {}` for its no-argument tool, and it goes on the wire as
    -- an empty ARRAY — not a valid JSON Schema. A validating client drops the
    -- tool, and some refuse the whole tools/list with it, so one plugin's
    -- one-line slip takes every other plugin's tools down too. The host is the
    -- only place that can catch it for everyone.
    mcp.register_tool("no_args", {
      inputSchema = { type = "object", properties = {} },
      handler = function()
        return "ok"
      end,
    })
    mcp.register_tool("nested", {
      inputSchema = {
        type = "object",
        properties = { opts = { type = "object", properties = {} } },
        required = {},
      },
      handler = function()
        return "ok"
      end,
    })
    local res = mcp.handle({ jsonrpc = "2.0", id = 7, method = "tools/list" })
    local json = vim.json.encode(res.result)
    assert.is_nil(json:find('"properties":[', 1, true), "an empty properties reached the wire as an array: " .. json)
    -- `required` really is an array, and must survive as one.
    assert.truthy(json:find('"required":[]', 1, true), json)
  end)

  it("string returns wrap as text content; other values render with vim.inspect", function()
    mcp.register_tool("echo", {
      handler = function(args)
        return "echo:" .. args.what
      end,
    })
    mcp.register_tool("tabular", {
      handler = function()
        return { 1, 2 }
      end,
    })
    local text, is_error = call("echo", { what = "hi" })
    assert.equal("echo:hi", text)
    assert.is_false(is_error)
    text = call("tabular", {})
    assert.equal(vim.inspect({ 1, 2 }), text)
  end)

  it("a handler returning a full result table passes through untouched", function()
    local rich = {
      content = { { type = "text", text = "structured" } },
      structuredContent = { answer = 42 },
      isError = false,
    }
    mcp.register_tool("rich", {
      handler = function()
        return rich
      end,
    })
    local res = mcp.handle({
      jsonrpc = "2.0",
      id = 7,
      method = "tools/call",
      params = { name = "rich" },
    })
    assert.rawequal(rich, res.result)
  end)

  it("a failing tool is an isError result, not a protocol error", function()
    mcp.register_tool("bomb", {
      handler = function()
        error("kaboom", 0)
      end,
    })
    local text, is_error = call("bomb", {})
    assert.is_true(is_error)
    assert.truthy(text:find("kaboom", 1, true))
  end)
end)

describe("tool registry", function()
  before_each(function()
    mcp._reset()
  end)

  it("register_tool validates its arguments", function()
    assert.has_error(function()
      mcp.register_tool("", { handler = function() end })
    end, "non-empty string")
    assert.has_error(function()
      mcp.register_tool("no_handler", {})
    end, "needs a handler")
  end)

  it("setup enables only the requested built-in tools", function()
    mcp.setup({ tools = { hello_world = true } })
    local res = mcp.handle({ jsonrpc = "2.0", id = 1, method = "tools/list" })
    assert.equal(1, #res.result.tools)
    assert.equal("hello_world", res.result.tools[1].name)
    local text, is_error = call("hello_world", {})
    assert.equal("hello_world", text)
    assert.is_false(is_error)
  end)

  it("setup with no opts registers nothing", function()
    mcp.setup()
    local res = mcp.handle({ jsonrpc = "2.0", id = 2, method = "tools/list" })
    assert.equal(0, #res.result.tools)
  end)
end)

describe("built-in exec_lua", function()
  before_each(function()
    mcp._reset()
    mcp.setup({ tools = { exec_lua = true } })
  end)

  it("runs code; strings come back as-is, other values via vim.inspect", function()
    local text, is_error = call("exec_lua", { code = "return 'plain', { 1 }" })
    assert.is_false(is_error)
    assert.equal("plain\n" .. vim.inspect({ 1 }), text)
  end)

  it("reports when nothing is returned", function()
    local text = call("exec_lua", { code = "local _ = 1" })
    assert.equal("(no value returned)", text)
  end)

  it("surfaces compile errors, runtime errors and bad input as tool errors", function()
    local text, is_error = call("exec_lua", { code = "this is not lua" })
    assert.is_true(is_error)
    assert.truthy(text:find("compile error", 1, true))
    text, is_error = call("exec_lua", { code = "error('boom')" })
    assert.is_true(is_error)
    assert.truthy(text:find("boom", 1, true))
    text, is_error = call("exec_lua", {})
    assert.is_true(is_error)
    assert.truthy(text:find("'code' must be", 1, true))
  end)
end)
