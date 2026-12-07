defmodule Mix.Tasks.Exagent.Gen.ActorTest do
  # Changes the working directory, so it cannot run concurrently.
  use ExUnit.Case, async: false

  alias Mix.Tasks.Exagent.Gen.Actor

  @actor "lib/shop/orders/order_actor.ex"
  @test "test/shop/orders/order_actor_test.exs"

  setup do
    dir = Path.join(System.tmp_dir!(), "exagent_gen_actor_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(shell)
      File.rm_rf!(dir)
    end)

    %{dir: dir}
  end

  # W7 criterion 1: the generated test passes as generated, without processes.
  test "the generated actor passes its generated run_handler test", %{dir: dir} do
    File.cd!(dir, fn -> Actor.run(["Shop.Orders.OrderActor"]) end)
    assert_received {:mix_shell, :info, ["* creating " <> @actor]}
    assert_received {:mix_shell, :info, ["* creating " <> @test]}

    actor = File.read!(Path.join(dir, @actor))
    assert actor =~ "defmodule Shop.Orders.OrderActor do"
    assert actor =~ "@behaviour ExAgent.Coordination.Actor"
    assert File.read!(Path.join(dir, @test)) =~ "run_handler(Actor, Actor.init(:input)"

    script = """
    ExUnit.start(autorun: true, seed: 0)
    Code.require_file(#{inspect(@actor)})
    Code.require_file(#{inspect(@test)})
    """

    {output, status} =
      System.cmd("elixir", ["-e", script],
        cd: dir,
        env: [{"ERL_LIBS", Path.join(Mix.Project.build_path(), "lib")}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ ~r/Result: 3 passed|3 tests, 0 failures/
    refute output =~ "warning"
  end

  test "an existing target is never overwritten and nothing is written", %{dir: dir} do
    target = Path.join(dir, @test)
    File.mkdir_p!(Path.dirname(target))
    File.write!(target, "host test\n")

    error =
      assert_raise Mix.Error, fn ->
        File.cd!(dir, fn -> Actor.run(["Shop.Orders.OrderActor"]) end)
      end

    assert error.message =~ "does not overwrite files"
    assert error.message =~ @test
    assert File.read!(target) == "host test\n"
    refute File.exists?(Path.join(dir, @actor))
  end

  test "rejects anything but one module name", %{dir: dir} do
    for argv <- [[], ["shop.actor"], ["Shop.Actor", "Other"], ["Shop..Actor"]] do
      assert_raise Mix.Error, ~r/mix exagent.gen.actor MyApp.Orders.OrderActor/, fn ->
        File.cd!(dir, fn -> Actor.run(argv) end)
      end
    end

    assert File.ls!(dir) == []
  end
end
