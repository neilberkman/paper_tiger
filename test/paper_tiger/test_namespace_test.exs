defmodule PaperTiger.TestNamespaceTest do
  # Mutates the shared Application env fallback, so it must not overlap
  # other tests that read it.
  use ExUnit.Case, async: false

  alias PaperTiger.Test, as: PTTest

  @shared_key :paper_tiger_shared_namespace

  test "a Task child resolves its caller's namespace without the shared env" do
    :ok = PTTest.checkout_paper_tiger(%{})
    test_pid = self()

    # Simulate a concurrent test overwriting the shared fallback.
    other = spawn(fn -> Process.sleep(:infinity) end)
    Application.put_env(:paper_tiger, @shared_key, other)

    assert Task.await(Task.async(fn -> PTTest.current_namespace() end)) == test_pid

    nested =
      Task.async(fn -> Task.await(Task.async(fn -> PTTest.current_namespace() end)) end)

    assert Task.await(nested) == test_pid

    Process.exit(other, :kill)
  end

  test "a process without callers or namespace falls back to the shared env" do
    parent = self()
    owner = spawn(fn -> Process.sleep(:infinity) end)
    Application.put_env(:paper_tiger, @shared_key, owner)

    spawn(fn -> send(parent, {:ns, PTTest.current_namespace()}) end)
    assert_receive {:ns, ^owner}

    Application.delete_env(:paper_tiger, @shared_key)
    Process.exit(owner, :kill)
  end
end
