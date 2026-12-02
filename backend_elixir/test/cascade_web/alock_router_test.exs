defmodule CascadeWeb.AlockRouterTest do
  use ExUnit.Case, async: false
  import Plug.Conn
  import Plug.Test
  alias Cascade.Auth.Token
  alias Cascade.Content.{Query, Store}
  @owner -8_810_001
  @other -8_810_002
  @odd -8_810_003

  setup do
    Query.execute(
      "INSERT INTO users (id, username, password_hash, display_name, auth_version) VALUES (?, 'alock-owner', 'x', 'Owner', 0), (?, 'alock-other', 'x', 'Other', 0), (?, 'odd name', 'x', 'Odd', 0)",
      [@owner, @other, @odd]
    )

    vault = Store.create_vault(@owner, %{name: "Alock test"})

    on_exit(fn ->
      Store.delete_vault(vault.id, @owner)
      Query.execute("DELETE FROM users WHERE id IN (?, ?, ?)", [@owner, @other, @odd])
    end)

    Query.execute(
      "INSERT INTO vault_members (vault_id, user_id, role, invited_by) VALUES (?, ?, 'editor', ?)",
      [vault.id, @odd, @owner]
    )

    {:ok, vault: vault}
  end

  defp request(vault, user, access \\ :user, extra_headers \\ [], operation \\ "lock") do
    identity = %{
      id: user,
      username:
        case user do
          @owner -> "alock-owner"
          @other -> "alock-other"
          @odd -> "odd name"
        end,
      auth_version: 0
    }

    token = if access == :agent, do: Token.sign_agent(identity), else: Token.sign_user(identity)

    conn(:post, "/api/vaults/#{vault.id}/alock/#{operation}", "invalid-dtob")
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("content-type", "application/vnd.dtob")
    |> then(fn conn ->
      Enum.reduce(extra_headers, conn, fn {k, v}, c -> put_req_header(c, k, v) end)
    end)
    |> CascadeWeb.Router.call(CascadeWeb.Router.init([]))
  end

  # A one-shot HTTP stand-in for the vault's alock daemon: answers 200 and tells the test the request headers.
  defp stub_daemon(vault) do
    parent = self()

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

    {:ok, port} = :inet.port(listen)

    spawn_link(fn ->
      with {:ok, socket} <- :gen_tcp.accept(listen, 5_000),
           {:ok, data} <- :gen_tcp.recv(socket, 0, 5_000) do
        send(parent, {:daemon_request, data})
        :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 0\r\nconnection: close\r\n\r\n")
        :gen_tcp.close(socket)
      end
    end)

    endpoint = %{
      root: vault.root_path,
      port: nil,
      directory: "/nonexistent-alock-stub",
      authorization: "Bearer stub",
      url: "http://127.0.0.1:#{port}"
    }

    :sys.replace_state(Cascade.Alock, &Map.put(&1, vault.id, endpoint))
    on_exit(fn -> :sys.replace_state(Cascade.Alock, &Map.delete(&1, vault.id)) end)
    :ok
  end

  defp daemon_headers(data) do
    data
    |> String.split("\r\n")
    |> Enum.flat_map(fn line ->
      case String.split(line, ":", parts: 2) do
        [k, v] -> [{String.downcase(k), String.trim(v)}]
        _ -> []
      end
    end)
  end

  test "the daemon is told the logged-in username, never one the client sent", %{vault: vault} do
    stub_daemon(vault)
    assert request(vault, @owner, :user, [{"x-alock-user", "alock-other"}]).status == 200
    assert_receive {:daemon_request, data}
    headers = daemon_headers(data)

    assert Enum.filter(headers, &(elem(&1, 0) == "x-alock-user")) == [
             {"x-alock-user", "alock-owner"}
           ]

    assert {"x-alock-namespace", "#{vault.id}:#{@owner}"} in headers
  end

  test "delete is forwarded to the daemon like the other write operations, and only for writers", %{
    vault: vault
  } do
    stub_daemon(vault)
    assert request(vault, @owner, :user, [], "delete").status == 200
    assert_receive {:daemon_request, data}
    assert data =~ "POST /delete"
    assert request(vault, @other, :user, [], "delete").status == 403
    assert request(vault, @owner, :user, [], "remove").status == 404
  end

  test "an account without a usable username is refused before anything is forwarded", %{
    vault: vault
  } do
    stub_daemon(vault)
    refused = request(vault, @odd)
    assert refused.status == 403
    assert refused.resp_body =~ "Authenticated username required"
    refute_receive {:daemon_request, _}, 300
    refute Cascade.Alock.attributable?(nil)
    refute Cascade.Alock.attributable?("")
    refute Cascade.Alock.attributable?(String.duplicate("a", 33))
    assert Cascade.Alock.attributable?("paulo")
  end

  test "write capability and vault membership are required before forwarding", %{vault: vault} do
    assert request(vault, @other).status == 403
    assert request(vault, @owner, :agent).status == 403

    unauthorized =
      conn(:post, "/api/vaults/#{vault.id}/alock/lock", "invalid-dtob")
      |> put_req_header("content-type", "application/vnd.dtob")
      |> CascadeWeb.Router.call(CascadeWeb.Router.init([]))

    assert unauthorized.status == 401
  end

  @tag skip: is_nil(System.get_env("FIZZER_ALOCK_BIN"))
  test "DTOB requests reach the same persistent native HTTP daemon", %{vault: vault} do
    first = request(vault, @owner)
    assert first.status == 400
    assert get_resp_header(first, "content-type") == ["application/vnd.dtob; charset=utf-8"]
    endpoint = :sys.get_state(Cascade.Alock)[vault.id]
    assert is_port(endpoint.port)
    assert request(vault, @owner).status == 400
    assert :sys.get_state(Cascade.Alock)[vault.id].port == endpoint.port
    assert Port.info(endpoint.port, :os_pid)
  end
end
