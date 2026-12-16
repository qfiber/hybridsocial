defmodule Hybridsocial.Federation.ObjectResolverTest do
  # async: false, the Req stub seam is global. Hosts are IP literals so that no
  # test needs DNS.
  use Hybridsocial.DataCase, async: false

  alias Hybridsocial.Federation.ObjectResolver

  @origin "https://203.0.113.10"
  @other "https://203.0.113.99"
  @note %{"id" => @origin <> "/n/1", "type" => "Note", "attributedTo" => @origin <> "/u/a"}

  setup do
    Application.put_env(:hybridsocial, :object_resolver_req_options, plug: {Req.Test, __MODULE__})
    on_exit(fn -> Application.delete_env(:hybridsocial, :object_resolver_req_options) end)
  end

  defp serve(object, type \\ "application/activity+json") do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type(type)
      |> Plug.Conn.send_resp(200, Jason.encode!(object))
    end)
  end

  test "accepts an object from its own server" do
    serve(@note)
    assert {:ok, @note} = ObjectResolver.resolve(@note["id"])
  end

  test "refuses an object that speaks for another server" do
    for forged <- [
          %{@note | "id" => @other <> "/n/1"},
          %{@note | "attributedTo" => @other <> "/u/a"},
          %{@note | "attributedTo" => [@origin <> "/u/a", %{"id" => @other <> "/u/a"}]},
          Map.put(@note, "actor", @other <> "/u/a"),
          %{@note | "attributedTo" => HybridsocialWeb.Endpoint.url() <> "/actors/x"},
          Map.delete(@note, "id")
        ] do
      serve(forged)
      assert {:error, :origin_mismatch} = ObjectResolver.resolve(@note["id"])
    end
  end

  test "a redirect doesn't let another server speak for the first" do
    Req.Test.stub(__MODULE__, fn
      %{host: "203.0.113.10"} = conn ->
        conn
        |> Plug.Conn.put_resp_header("location", @other <> "/x")
        |> Plug.Conn.send_resp(302, "")

      conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/activity+json")
        |> Plug.Conn.send_resp(200, Jason.encode!(@note))
    end)

    assert {:error, :origin_mismatch} = ObjectResolver.resolve(@note["id"])
  end

  test "refuses a redirect into our network and a plain JSON file" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("location", "http://127.0.0.1:9200/")
      |> Plug.Conn.send_resp(302, "")
    end)

    assert {:error, {:blocked_url, :private_ip}} = ObjectResolver.resolve(@note["id"])

    serve(@note, "application/json")
    assert {:error, :not_activitypub} = ObjectResolver.resolve(@note["id"])
  end
end
