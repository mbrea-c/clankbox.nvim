-- The stdio shim, end to end: a REAL `nvim -l shim.lua` child connects back
-- to THIS nvim over $NVIM and relays newline-delimited JSON-RPC frames to the
-- live registry. The only spec that spawns a process; everything it needs
-- ships with nvim itself (vim.v.progpath), so it never skips.

local mcp = require("clankbox")

-- Collects decoded response frames from the shim's stdout. Chunks may split
-- mid-line, so reassemble on newlines before decoding.
local function start_shim(frames)
  local addr = vim.fn.serverstart()
  local partial = ""
  local job = vim.fn.jobstart({ vim.v.progpath, "-l", "shim.lua" }, {
    env = { NVIM = addr },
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
  return job
end

local function send(job, frame)
  vim.fn.chansend(job, vim.json.encode(frame) .. "\n")
end

describe("stdio shim", function()
  it("relays initialize and tools/call to the live registry; notifications get no reply", function()
    mcp._reset()
    mcp.register_tool("shim_probe", {
      description = "spec probe",
      handler = function(args)
        return "probe:" .. tostring(args.x)
      end,
    })

    local frames = {}
    local job = start_shim(frames)

    send(job, { jsonrpc = "2.0", id = 1, method = "initialize", params = vim.empty_dict() })
    send(job, { jsonrpc = "2.0", method = "notifications/initialized" })
    send(job, {
      jsonrpc = "2.0",
      id = 2,
      method = "tools/call",
      params = { name = "shim_probe", arguments = { x = 7 } },
    })

    vim.wait(5000, function()
      return #frames >= 2
    end, 10)
    assert.equal(2, #frames) -- the notification produced nothing
    assert.equal(1, frames[1].id)
    assert.equal("clankbox", frames[1].result.serverInfo.name)
    assert.equal(2, frames[2].id)
    assert.equal("probe:7", frames[2].result.content[1].text)

    -- closing stdin is the spec's shutdown signal; the shim must exit cleanly
    vim.fn.chanclose(job, "stdin")
    local status = vim.fn.jobwait({ job }, 4000)[1]
    assert.equal(0, status)
    mcp._reset()
  end)

  it("serves sync calls while an async call is pending, then delivers it via polling", function()
    mcp._reset()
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

    local frames = {}
    local job = start_shim(frames)

    send(job, { jsonrpc = "2.0", id = 1, method = "initialize", params = vim.empty_dict() })
    vim.wait(5000, function()
      return #frames >= 1
    end, 10)

    send(job, {
      jsonrpc = "2.0",
      id = 2,
      method = "tools/call",
      params = { name = "slow_async", arguments = vim.empty_dict() },
    })
    send(job, {
      jsonrpc = "2.0",
      id = 3,
      method = "tools/call",
      params = { name = "quick", arguments = vim.empty_dict() },
    })

    -- the sync call must answer while the async one is still open
    vim.wait(5000, function()
      return #frames >= 2
    end, 10)
    assert.equal(2, #frames)
    assert.equal(3, frames[2].id)
    assert.equal("quick!", frames[2].result.content[1].text)
    assert.is_not_nil(finish)

    -- complete the async call; the shim's poll loop must pick it up
    finish("finally")
    vim.wait(5000, function()
      return #frames >= 3
    end, 10)
    assert.equal(3, #frames)
    assert.equal(2, frames[3].id)
    assert.equal("finally", frames[3].result.content[1].text)

    vim.fn.chanclose(job, "stdin")
    local status = vim.fn.jobwait({ job }, 4000)[1]
    assert.equal(0, status)
    mcp._reset()
  end)
end)
