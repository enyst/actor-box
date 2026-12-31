defmodule ActorBox.Unhandled do
  @moduledoc """
  An error the Python server does not catch in a route: the router answers
  its generic 500 (`detail: "Internal Server Error"`, the exception's
  message and a fresh error id).
  """
  defexception [:message]
end
