defmodule Hybridsocial.Security.UrlValidatorTest do
  use ExUnit.Case, async: true

  alias Hybridsocial.Security.UrlValidator

  test "refuses internal addresses however they are written" do
    for host <- ~w(127.0.0.1 10.0.0.5 172.20.0.1 192.168.1.1 169.254.169.254 100.64.0.1 0.0.0.0
                   224.0.0.1 2130706433 0x7f.1 localhost [::1] [::ffff:127.0.0.1] [fd00::1]) do
      assert {:error, _} = UrlValidator.validate("http://#{host}/"), "allowed #{host}"
    end

    assert {:error, :invalid_scheme} = UrlValidator.validate("file:///etc/passwd")
  end

  test "returns the address it checked" do
    assert UrlValidator.resolve("https://203.0.113.10/x") == {:ok, {203, 0, 113, 10}}
    assert UrlValidator.validate("https://203.0.113.10/x") == :ok
  end
end
