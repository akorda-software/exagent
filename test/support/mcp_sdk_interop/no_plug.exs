# Run in a fresh Elixir VM after MIX_ENV=test mix compile. The caller can
# select the build with MIX_BUILD_PATH. Only dependency BEAM paths are reused.
build = System.get_env("MIX_BUILD_PATH", "_build/test")
lib = Path.expand("lib", build)
ebin = Path.join([lib, "exagent", "ebin"])
paths = Path.wildcard(Path.join(lib, "*/ebin")) -- [Path.join(lib, "plug/ebin")]
Code.prepend_paths(paths)
false = Code.ensure_loaded?(Plug.Conn)
Code.compiler_options(ignore_module_conflict: true)
[{ExAgent.MCP.Server.Catalog, _}] = Code.compile_file("lib/exagent/mcp/server/catalog.ex")
[{ExAgent.MCP.Server.Exchange, _}] = Code.compile_file("lib/exagent/mcp/server/exchange.ex")
[{ExAgent.MCP.Server.Tools, _}] = Code.compile_file("lib/exagent/mcp/server/tools.ex")
[{ExAgent.MCP.Server, _}] = Code.compile_file("lib/exagent/mcp/server.ex")
[] = Code.compile_file("lib/exagent/mcp/server/plug.ex")
{:ok, server} = ExAgent.MCP.Server.start_link(tools: [])
:ok = GenServer.stop(server)
# Hide the previous build's optional adapter as well, to check actual module availability.
true = Code.delete_path(ebin)
false = Code.ensure_loaded?(ExAgent.MCP.Server.Plug)
true = Code.ensure_loaded?(ExAgent.MCP.Server)
IO.puts("Core compiled and started without Plug; no server Plug module defined.")
