-- exec_lua: run arbitrary Lua in this nvim and return the result(s).
--
-- SECURITY: this grants a connected MCP client full access to the vim API and
-- the host (io/os/spawn). It is exposed deliberately; gate which clients you
-- connect accordingly. It's the highest-leverage single tool — the whole editor
-- API without per-feature wrappers — which is also why it's dangerous.
-- Returns a tool def; clankbox.setup registers it only when enabled in settings.
return {
  description = table.concat({
    "Execute Lua code inside the running Neovim instance and return the result.",
    "Full access to the `vim` API (vim.api, vim.fn, vim.diagnostic, buffers, ...).",
    "Use an explicit `return <expr>` to send a value back; the return value is",
    "rendered with vim.inspect (strings are returned as-is).",
  }, " "),
  inputSchema = {
    type = "object",
    properties = {
      code = {
        type = "string",
        description = "Lua source to execute. Example: `return vim.api.nvim_buf_get_name(0)`",
      },
    },
    required = { "code" },
  },
  handler = function(args)
    local code = args.code
    if type(code) ~= "string" or code == "" then
      error("'code' must be a non-empty string")
    end

    -- Compile errors are surfaced as tool errors (isError) by the registry's
    -- pcall, same as runtime errors from running the chunk.
    local chunk, compile_err = load(code, "=exec_lua")
    if not chunk then
      error("compile error: " .. tostring(compile_err))
    end

    -- Collect all return values; let runtime errors propagate to the registry.
    local returned = { chunk() }
    if #returned == 0 then
      return "(no value returned)"
    end

    local parts = {}
    for i = 1, #returned do
      local v = returned[i]
      parts[i] = type(v) == "string" and v or vim.inspect(v)
    end
    return table.concat(parts, "\n")
  end,
}
