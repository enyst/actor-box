defmodule ActorBox.Git.API do
  @moduledoc """
  `git_router.py`'s display routes, at `/api/git/...` and at
  `/api/conversations/{runtime_conversation_id}/git/...`: `changes`,
  `diff`, `commits` and `commits/{sha}/changes`.

  A reader gets git data only for a path the file routes would serve. A
  folder that is not a repository has no changes, no commits and an empty
  diff; any other git failure is a 400 with its message.
  """

  alias ActorBox.{Git, IdleClock, Lax, PyJSON, Requests}
  alias ActorBox.Conversations.API, as: ConversationsAPI
  alias ActorBox.Files.Policy

  @sha_pattern "^[0-9a-fA-F]{4,64}$"

  @doc "`GET /git/changes`."
  def changes(query_string, principal) do
    query = ConversationsAPI.query(query_string)

    with {:ok, p} <- collect(path: required(query, "path"), ref: {:ok, last(query, "ref")}),
         :ok <- reader(principal, p.path),
         :ok <- IdleClock.mark(),
         {:ok, path} <- repo_path(p.path) do
      case Git.changes(path, p.ref) do
        {:ok, changes} -> {:json, 200, Enum.map(changes, &change/1)}
        {:error, {:repository, _}} -> {:json, 200, []}
        {:error, {_, message}} -> invalid(message)
      end
    end
  end

  @doc "`GET /git/diff`."
  def diff(query_string, principal) do
    query = ConversationsAPI.query(query_string)

    with {:ok, p} <-
           collect(
             path: required(query, "path"),
             ref: {:ok, last(query, "ref")},
             commit: sha(last(query, "commit"), ["query", "commit"])
           ),
         :ok <- exclusive(p),
         :ok <- reader(principal, p.path),
         :ok <- IdleClock.mark(),
         {:ok, path} <- repo_path(p.path) do
      result = if p.commit, do: Git.commit_file_diff(path, p.commit), else: Git.diff(path, p.ref)

      case result do
        {:ok, {modified, original}} ->
          {:json, 200, PyJSON.object(modified: modified, original: original)}

        {:error, {:repository, _}} ->
          {:json, 200, PyJSON.object(modified: nil, original: nil)}

        {:error, {_, message}} ->
          invalid(message)
      end
    end
  end

  @doc "`GET /git/commits`."
  def commits(query_string, principal) do
    query = ConversationsAPI.query(query_string)

    with {:ok, p} <- collect(path: required(query, "path"), limit: limit(query)),
         :ok <- reader(principal, p.path),
         :ok <- IdleClock.mark(),
         {:ok, path} <- repo_path(p.path) do
      case Git.commits(path, p.limit) do
        {:ok, {commits, more}} ->
          {:json, 200,
           PyJSON.object(
             commits:
               Enum.map(commits, fn c ->
                 PyJSON.object(
                   sha: c.sha,
                   short_sha: c.short_sha,
                   subject: c.subject,
                   author: c.author,
                   timestamp: c.timestamp
                 )
               end),
             has_more: more
           )}

        {:error, {:repository, _}} ->
          {:json, 200, PyJSON.object(commits: [], has_more: false)}

        {:error, {_, message}} ->
          invalid(message)
      end
    end
  end

  @doc "`GET /git/commits/{sha}/changes`."
  def commit_changes(raw_sha, query_string, principal) do
    query = ConversationsAPI.query(query_string)

    with {:ok, p} <-
           collect(sha: sha(raw_sha, ["path", "sha"]), path: required(query, "path")),
         :ok <- reader(principal, p.path),
         :ok <- IdleClock.mark(),
         {:ok, path} <- repo_path(p.path) do
      case Git.commit_changes(path, p.sha) do
        {:ok, changes} -> {:json, 200, Enum.map(changes, &change/1)}
        {:error, {:repository, _}} -> {:json, 200, []}
        {:error, {_, message}} -> invalid(message)
      end
    end
  end

  @doc "The parameter errors of each route, for the conversation-addressed aliases."
  def errors(:changes, _sha, query_string),
    do: errors_of(path: required(ConversationsAPI.query(query_string), "path"))

  def errors(:diff, _sha, query_string) do
    query = ConversationsAPI.query(query_string)

    errors_of(
      path: required(query, "path"),
      commit: sha(last(query, "commit"), ["query", "commit"])
    )
  end

  def errors(:commits, _sha, query_string) do
    query = ConversationsAPI.query(query_string)
    errors_of(path: required(query, "path"), limit: limit(query))
  end

  def errors(:commit_changes, sha, query_string),
    do:
      errors_of(
        sha: sha(sha, ["path", "sha"]),
        path: required(ConversationsAPI.query(query_string), "path")
      )

  defp errors_of(params),
    do: Enum.flat_map(params, fn {_, r} -> with({:error, e} <- r, do: e, else: (_ -> [])) end)

  # The SDK's GitChange serializes its path with to_posix_path, which turns
  # every backslash into a slash, even in a POSIX file name.
  defp change({status, path}),
    do: PyJSON.object(status: status, path: String.replace(path, "\\", "/"))

  defp invalid(message), do: {:json, 400, %{detail: message}}

  defp exclusive(%{ref: ref, commit: commit}) when ref != nil and commit != nil,
    do: invalid("'ref' and 'commit' are mutually exclusive")

  defp exclusive(_), do: :ok

  # _check_reader_path.
  defp reader(%{role: :read}, path) do
    with {:ok, path} <- repo_path(path) do
      case Policy.check(Policy.current(), path) do
        {:ok, _} -> :ok
        {:error, response} -> response
      end
    end
  end

  defp reader(_principal, _path), do: :ok

  # _repo_path: an empty path would be the server's own folder.
  defp repo_path(""), do: invalid("'path' must not be empty")
  defp repo_path(path), do: {:ok, path}

  defp collect(params) do
    case errors_of(params) do
      [] -> {:ok, Map.new(params, fn {k, {:ok, v}} -> {k, v} end)}
      errors -> Requests.unprocessable(errors)
    end
  end

  defp last(query, name),
    do: Enum.reduce(query, nil, fn {k, v}, found -> if k == name, do: v, else: found end)

  defp required(query, name) do
    case last(query, name) do
      nil ->
        {:error,
         [PyJSON.object(type: "missing", loc: ["query", name], msg: "Field required", input: nil)]}

      value ->
        {:ok, value}
    end
  end

  defp sha(nil, _loc), do: {:ok, nil}

  defp sha(value, loc) do
    if Regex.match?(~r/\A[0-9a-fA-F]{4,64}\z/, value),
      do: {:ok, value},
      else:
        {:error,
         [
           PyJSON.object(
             type: "string_pattern_mismatch",
             loc: loc,
             msg: "String should match pattern '#{@sha_pattern}'",
             input: value,
             ctx: PyJSON.object(pattern: @sha_pattern)
           )
         ]}
  end

  # `int`, ge=1, le=200, default 50.
  defp limit(query) do
    loc = ["query", "limit"]

    case last(query, "limit") do
      nil ->
        {:ok, 50}

      raw ->
        case Lax.int(raw) do
          {:ok, n} when n < 1 ->
            {:error,
             [
               PyJSON.object(
                 type: "greater_than_equal",
                 loc: loc,
                 msg: "Input should be greater than or equal to 1",
                 input: raw,
                 ctx: PyJSON.object(ge: 1)
               )
             ]}

          {:ok, n} when n > 200 ->
            {:error,
             [
               PyJSON.object(
                 type: "less_than_equal",
                 loc: loc,
                 msg: "Input should be less than or equal to 200",
                 input: raw,
                 ctx: PyJSON.object(le: 200)
               )
             ]}

          {:ok, n} ->
            {:ok, n}

          {:error, type, msg} ->
            {:error, [PyJSON.object(type: type, loc: loc, msg: msg, input: raw)]}
        end
    end
  end
end
