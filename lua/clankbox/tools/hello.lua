-- Demo tool + template for authoring your own. Returns a tool def; the registry
-- (clankbox.setup) registers it when enabled in settings.
return {
  description = "Always returns the string hello_world",
  -- no inputs; registry defaults inputSchema to an open object
  handler = function(_args)
    return "hello_world"
  end,
}
