defmodule ExAgent.Test.Image do
  @moduledoc false

  # A one-pixel grayscale PNG.
  def png_base64 do
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGP4DwABAQEAsTj2FAAAAABJRU5ErkJggg=="
  end

  def sandbox_capture!(model) do
    image = Base.decode64!(png_base64())

    run = fn _, _, _ ->
      {:ok,
       %{
         status: "exited",
         exit_code: 0,
         truncated: false,
         text: "",
         capture: {"image/png", image}
       }}
    end

    backend = ExUnit.Callbacks.start_supervised!({ExAgent.Sandbox.Memory, run: run})

    sandbox =
      ExAgent.Sandbox.new(
        backend: {ExAgent.Sandbox.Memory, backend},
        scope: "profile-fixture",
        identity: %{"id" => "profile-fixture", "version" => "1"}
      )

    id = "tool-" <> String.duplicate("a", 64)
    {:ok, _} = ExAgent.Sandbox.execute(sandbox, id, "fixture")

    tool =
      Enum.find(ExAgent.Sandbox.tools(sandbox, model: model), &(&1.name == "sandbox_capture"))

    {tool, id}
  end
end
