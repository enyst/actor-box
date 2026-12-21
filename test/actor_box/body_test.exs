defmodule ActorBox.BodyTest do
  use ExUnit.Case, async: true

  alias ActorBox.{Body, PyJSON}

  # FastAPI's answers, recorded with the agent server's own 422 handler
  # (scripts/fixtures/gen_validation.py).
  @fixture "test/fixtures/init_request_fastapi.json" |> File.read!() |> JSON.decode!()

  defp answer(body, content_type) do
    with {:ok, parsed} <- Body.read(body || "", content_type),
         {:ok, value} <- Body.validate("InitRequest", parsed) do
      {200, value}
    else
      {:error, status, response} -> {status, response |> PyJSON.encode!() |> JSON.decode!()}
    end
  end

  test "InitRequest bodies get FastAPI's status and errors, byte for byte" do
    for {name,
         %{"body" => body, "content_type" => type, "status" => status, "response" => expected}} <-
          @fixture["cases"] do
      {got_status, got} = answer(body, type)
      assert got_status == status, "#{name}: status #{got_status}, Python #{status}"

      case status do
        200 ->
          assert Enum.sort(Map.keys(got)) == expected["fields_set"], name

          # Compare plain values; nested models carry their defaults in the
          # dump, and pydantic masks secrets there.
          for {key, value} <- expected["value"],
              not is_map(value) or key == "env",
              not is_list(value) or not is_map(hd(value ++ [nil])),
              not String.contains?(inspect(value), "**********") do
            assert got[key] == value,
                   "#{name}: #{key} is #{inspect(got[key])}, Python #{inspect(value)}"
          end

        500 ->
          assert Map.delete(got, "error_id") == expected, name

        _ ->
          assert got == expected,
                 "#{name}:\n#{inspect(got, pretty: true)}\nPython:\n#{inspect(expected, pretty: true)}"
      end
    end
  end

  test "the 422 text is the bytes Python sends" do
    {:ok, parsed} =
      Body.read(~S({"webhooks":[{"headers":{"Authorization":"Bearer S"}}]}), "application/json")

    {:error, 422, response} = Body.validate("InitRequest", parsed)

    assert PyJSON.encode!(response) ==
             ~S({"detail":[{"type":"missing","loc":["body","webhooks",0,"base_url"],"msg":"Field required","input":{"headers":{"Authorization":"<redacted>"}}}]})
  end
end
