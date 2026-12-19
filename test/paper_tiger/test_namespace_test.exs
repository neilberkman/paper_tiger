defmodule PaperTiger.TestNamespaceTest do
  # Mutates the shared Application env fallback, so it must not overlap
  # other tests that read it.
  use ExUnit.Case, async: false

  alias PaperTiger.Test, as: PTTest

  @shared_key :paper_tiger_shared_namespace

  setup do
    on_exit(fn -> Application.delete_env(:paper_tiger, @shared_key) end)
  end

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

  test "the hackney adapter sends the caller's namespace from a Task child" do
    :ok = PTTest.checkout_paper_tiger(%{})
    expected = inspect(self())

    # Simulate a concurrent test overwriting the shared fallback.
    other = spawn(fn -> Process.sleep(:infinity) end)
    Application.put_env(:paper_tiger, @shared_key, other)

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 2_000)
        {:ok, request} = :gen_tcp.recv(socket, 0, 2_000)
        :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 0\r\nconnection: close\r\n\r\n")
        :gen_tcp.close(socket)
        request
      end)

    fn -> PaperTiger.StripityStripeHackney.request(:get, "http://localhost:#{port}/", [], "", []) end
    |> Task.async()
    |> Task.await()

    assert Task.await(server) =~ "x-paper-tiger-namespace: #{expected}"

    :gen_tcp.close(listener)
    Process.exit(other, :kill)
  end
end
