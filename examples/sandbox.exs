# EXAGENT_OFFLINE=1 mix run examples/sandbox.exs
# EXAGENT_OFFLINE=1 mix run examples/sandbox.exs --docker
alias ExAgent.{Jobs, Message, Permissions, Sandbox}
alias ExAgent.Message.Part
alias ExAgent.Models.Test

png =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGP4DwABAQEAsTj2FAAAAABJRU5ErkJggg=="

code = """
import base64, pathlib
print(6 * 7)
pathlib.Path("/tmp/capture.png").write_bytes(base64.b64decode("#{png}"))
"""

{adapter, executor} =
  case System.argv() do
    ["--docker"] ->
      image = System.get_env("EXAGENT_SANDBOX_IMAGE", "python:3.13-alpine")
      socket = System.get_env("EXAGENT_SANDBOX_SOCKET", "/var/run/docker.sock")
      {:ok, executor} = Sandbox.Docker.start_link(image: image, socket: socket)
      {Sandbox.Docker, executor}

    [] ->
      {:ok, executor} =
        Sandbox.Memory.start_link(
          run: fn _, ^code, _ ->
            {:ok,
             %{
               status: "exited",
               exit_code: 0,
               truncated: false,
               text: "42\n",
               capture: {"image/png", Base.decode64!(png)}
             }}
          end
        )

      {Sandbox.Memory, executor}
  end

{:ok, jobs} = Jobs.start_link()

sandbox =
  Sandbox.new(
    backend: {adapter, executor},
    scope: "authenticated-example",
    identity: %{"id" => "python-demo", "version" => "1"}
  )

call = fn name, id, args -> %Part.ToolCall{tool_name: name, tool_call_id: id, args: args} end

build = fn calls ->
  model = %Test{script: [{:tool_calls, calls}, "Done."]}
  ExAgent.new(model: model, tools: Sandbox.tools(sandbox, model: model, jobs: jobs))
end

permissions =
  Permissions.new!(
    default: :deny,
    rules: [{"sandbox_start", :ask}, {"sandbox_read", :allow}, {"sandbox_capture", :allow}]
  )

# The demo reviewer accepts only the fixed program above.
approve = fn
  %Part.ToolCall{tool_name: "sandbox_start", args: %{"code" => ^code}} -> :approve
  _ -> :deny
end

try do
  runner = build.([call.("sandbox_start", "start", %{"code" => code})])

  {:ok, submitted} =
    ExAgent.run(runner, "Run the example.", permissions: permissions, approve: approve)

  %Part.ToolReturn{content: %{"operation_id" => id, "status" => "submitted"}} =
    Enum.find(Message.parts(submitted.new_messages), &is_struct(&1, Part.ToolReturn))

  {:ok, %{id: ^id, status: :succeeded}} = Jobs.wait(jobs, id, 15_000)
  args = %{"operation_id" => id}

  reader =
    build.([call.("sandbox_read", "read", args), call.("sandbox_capture", "capture", args)])

  {:ok, result} = ExAgent.run(reader, "Read the result.", permissions: permissions)

  [
    %Part.ToolReturn{content: %{"text" => "42\n", "exit_code" => 0}},
    %Part.ToolReturn{content: %ExAgent.Tool.Content{parts: [%{"data" => ^png}]}}
  ] = Enum.filter(Message.parts(result.new_messages), &is_struct(&1, Part.ToolReturn))

  :ok = Sandbox.destroy(sandbox, id)
  IO.puts("PASS sandbox job, scoped transcript and PNG capture")
after
  GenServer.stop(jobs)
  GenServer.stop(executor)
end
