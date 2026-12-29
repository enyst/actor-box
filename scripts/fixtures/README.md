# Test fixtures from the Python server

`test/fixtures/jwt_joserfc.json` holds tokens signed by joserfc (the Python
server's JWT library) and the Python server's own verdict on each
(`verify_token`, at the fixture's fixed `now`). actor-box's tests require the
same verdicts. Regenerate from a checkout of `openhands-agent-server` with
its environment synced (`uv sync`):

```sh
cd /tmp   # keep the checkout's modules off the path except through the venv
$AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_jwt.py > $ACTOR_BOX/test/fixtures/jwt_joserfc.json
$AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/expect_jwt.py $ACTOR_BOX/test/fixtures/jwt_joserfc.json
```

The fixture's private key exists only so a later test can sign new cases;
it protects nothing.

## Static files

`test/fixtures/static_starlette.json` records Starlette's `Range` header
parsing and Python's `mimetypes` guesses (built-in tables only);
`priv/python/mimetypes.json` holds those tables for the server, which then
reads the system's `mime.types` files as Python does:

```sh
cd /tmp
$AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_static.py > $ACTOR_BOX/test/fixtures/static_starlette.json
$AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_mime.py > $ACTOR_BOX/priv/python/mimetypes.json
```

## Request bodies

`test/fixtures/pyjson_cases.json` records Python's `json.loads` on raw
request bytes (value, or error message and position).
`test/fixtures/init_request_fastapi.json` records FastAPI's answer to
`InitRequest` bodies, through a one-route app with the agent server's own
422 handler. Regenerate both the same way:

```sh
cd /tmp
$AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_pyjson.py > $ACTOR_BOX/test/fixtures/pyjson_cases.json
$AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_validation.py \
  $ACTOR_BOX/scripts/fixtures/init_request_cases.json > $ACTOR_BOX/test/fixtures/init_request_fastapi.json
```

## Cipher

`test/fixtures/cipher_sdk.json` holds Fernet tokens the SDK's `Cipher` made
under a current and a previous key, one made from fixed parts (timestamp and
IV) that actor-box must reproduce byte for byte, and tokens it must refuse:

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_cipher.py > $ACTOR_BOX/test/fixtures/cipher_sdk.json
```

## Settings

`priv/python/settings_models.json` is the settings models as data, for
`ActorBox.Settings.Model`: the validation JSON schema of `PersistedSettings`
(descriptions and UI metadata dropped; the free-form `str` branch that
`SkipJsonSchema` hides from the published schema shown), and per model what
the schema cannot say: fields a dump leaves out, computed fields, the
`extra` policy, `SecretField` options, `default_factory` values (as the
input that validates to them; the clock factory of
`AgentContext.current_datetime` as a marker), the compact MCP serializer,
and the constants the migrations need. The same file holds the SDK's
`Event` union (every event class the agent server imports, with the
`Tool` the MCP types define renamed `Tool__mcp_types._types` where it
collides), with the markers of the events' id and clock factories, the
`exclude_if` fields a falsy value leaves out, each kind's class path and
each discriminated base's kinds in the SDK's order. `test/fixtures/settings_pydantic.json`
records what `PersistedSettings.from_persisted` and `FileSettingsStore` make
of settings files: dumps in each secret mode, pydantic's errors, the
exceptions, the store's verdicts, and the bytes of a plaintext save.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_settings_schema.py > $ACTOR_BOX/priv/python/settings_models.json
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_settings.py > $ACTOR_BOX/test/fixtures/settings_pydantic.json
```

The same model data covers the bodies of the settings routes
(`MCPServerPatch`, `SecretCreateRequest`), `secrets.json` (`Secrets`,
`CustomSecret`), the bodies of the profile, provider-connection and
subscription routes (`SaveProfileRequest`, `ValidateProfileRequest`,
`RenameProfileRequest`, `ProviderConnectionCreateRequest`,
`ProviderConnectionUpdateRequest`, `SubscriptionDevicePollRequest`),
`llm-provider-connections/connections.json`
(`PersistedProviderConnections`), and the agent and meta-profiles
(`OpenHandsAgentProfile`, `ACPAgentProfile`, `AgentProfileInfo`,
`RenameAgentProfileRequest`, `MetaProfileInfo`; a `uuid4` default factory
as a marker, plus the constants `agent_profile_schema_version` and
`builtin_tools_with_params`), and `workspaces.json` with the workspaces
routes' bodies (`PersistedWorkspaces`, `AddWorkspacesRequest`,
`AddWorkspaceParentsRequest`, and the constant `workspaces_schema_version`),
and a conversation's files and answers (`StoredConversation` for
`meta.json`, `ConversationState` for `base_state.json`, `ConversationInfo`
and `ConversationPage`, with every model under them; `time` and `utcnow`
default-factory markers, and the constant `kind_bases`, the SDK's
`DiscriminatedUnionMixin` bases by qualified name).
Each model also records `by_name` (`populate_by_name`) and
`exclude_if_none` (fields left out of a dump when `None`).

The settings routes: `priv/python/agent_settings_schema.json` and
`priv/python/conversation_settings_schema.json` are the bytes the Python
server serves for the two form schemas (the generator checks that two
exports agree); `test/fixtures/settings_http.json` records the Python
server's answers to the settings, secrets and experimental-feature routes,
scenario by scenario (see the script's docstring and docs/conformance.md):

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_settings_schemas.py $ACTOR_BOX/priv/python
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_settings_http.py $ACTOR_BOX > $ACTOR_BOX/test/fixtures/settings_http.json
```

## LLM profiles, catalog and provider connections

`priv/python/llm_catalog.json` is the LLM catalog the server serves: the
providers, every supported model, the SDK's verified models and the ChatGPT
subscription models, from LiteLLM's bundled model map (the script sets
`LITELLM_LOCAL_MODEL_COST_MAP`, so the snapshot does not depend on the
network). `test/fixtures/profiles_http.json` records the Python server's
answers to the `/api/profiles` and `/api/llm` routes and the files they
leave, scenario by scenario (see the script's docstring and
docs/conformance.md); it checks each model list it records against the
catalog snapshot, so regenerate the snapshot first. `QA_ONLY=<scenario
name>` records one scenario, for debugging.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_llm_catalog.py > $ACTOR_BOX/priv/python/llm_catalog.json
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_profiles_http.py $ACTOR_BOX > $ACTOR_BOX/test/fixtures/profiles_http.json
```

## Agent profiles and meta-profiles

`test/fixtures/agent_profiles_http.json` records the Python server's
answers to the `/api/agent-profiles` and `/api/meta-profiles` routes and
the files they leave, scenario by scenario (see the script's docstring and
docs/conformance.md). It takes about a minute; run it in the foreground.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_agent_profiles_http.py > $ACTOR_BOX/test/fixtures/agent_profiles_http.json
```

## Workspaces

`test/fixtures/workspaces_http.json` records the Python server's answers
to the `/api/workspaces` routes and the `workspaces.json` they leave,
scenario by scenario (see the script's docstring and docs/conformance.md):

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_workspaces_http.py > $ACTOR_BOX/test/fixtures/workspaces_http.json
```

## Files

`test/fixtures/files_http.json` records the Python server's answers to the
file routes (`/api/file/...` and the `/api/conversations/{id}/file/...`
aliases) on a temporary tree, with the tree afterwards, scenario by
scenario (see the script's docstring and docs/conformance.md, "F14").
About a minute; run it as root for the permission scenario (`chattr +i`).
`QA_ONLY=<scenario name>` records one scenario.
Long values that are mostly one short unit repeated (the multi-MiB
uploads) are stored as `"<key>_repeat": {prefix, unit, count, suffix}`,
which the replay expands, so the fixture stays about 0.5 MB.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_files_http.py > $ACTOR_BOX/test/fixtures/files_http.json
```

## Bash routes

`test/fixtures/bash_http.json` records the Python server's answers to the
bash routes and the bash socket, scenario by scenario (see the script's
docstring and docs/conformance.md, "The bash routes"). About a minute.
`QA_ONLY=<scenario name>` records one scenario.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_bash_http.py > $ACTOR_BOX/test/fixtures/bash_http.json
```

## Git routes

`test/fixtures/git_http.json` records the Python server's answers to the
git routes (see the script's docstring and docs/conformance.md, "F15, how
it was run"). A few seconds.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_git_http.py > $ACTOR_BOX/test/fixtures/git_http.json
```

## The MCP server probe

`test/fixtures/mcp_test_http.json` records the Python server's answers to
`POST /api/mcp/test` (see the script's docstring and docs/conformance.md,
"The MCP server probe"). It needs Elixir on PATH, for the test MCP server.
About a minute. Scenario names as arguments record only those.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_mcp_test_http.py > $ACTOR_BOX/test/fixtures/mcp_test_http.json
```

## Skills routes

`test/fixtures/skills_http.json` records the Python server's answers to the
`/api/skills` routes (see the script's docstring and docs/conformance.md,
"The /api/skills routes"). A few seconds. `QA_ONLY=<scenario name>`
records one scenario.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_skills_http.py > $ACTOR_BOX/test/fixtures/skills_http.json
```

## Plugins routes

`test/fixtures/plugins_http.json` records the Python server's answers to the
`/api/plugins` routes (see the script's docstring and docs/conformance.md,
"The /api/plugins routes"). A few seconds. `QA_ONLY=<scenario name>`
records one scenario.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_plugins_http.py > $ACTOR_BOX/test/fixtures/plugins_http.json
```

## Marketplace catalogs

`test/fixtures/catalogs_http.json` records the Python server's two public
marketplace catalogs from a local stand-in for the extensions repository
(see the script's docstring and docs/conformance.md, "The public
marketplace catalogs"). A few seconds.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_catalogs_http.py > $ACTOR_BOX/test/fixtures/catalogs_http.json
```

## Conversations

`test/fixtures/conversations_http.json` records conversations directories
a Python server created and the answers of a second server started on each
to the conversation read routes (see the script's docstring and
docs/conformance.md). `priv/python/reasoning_effort.json` records which
model names offer a reasoning-effort setting (the SDK's
`supports_reasoning_effort`, which `ConversationInfo.available_efforts`
needs); it takes about two minutes, and tries the OpenHands proxy for its
models, which a sandbox without network refuses.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_reasoning_effort.py $ACTOR_BOX/priv/python/llm_catalog.json > $ACTOR_BOX/priv/python/reasoning_effort.json
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_conversations_http.py > $ACTOR_BOX/test/fixtures/conversations_http.json
```

`test/fixtures/conversations_lifecycle_http.json` records the Python
server creating, patching, archiving and deleting conversations, with its
answers and every file change (see the script's docstring and
docs/conformance.md), conversations launched from agent profiles included
(the LLM, agent and meta-profile stores laid down by `write` steps, the
public skill catalog off with `OH_PUBLIC_SKILLS_ENABLED=false`);
`gen_agent_run_http.py` runs one such launch, as the UI sends it, to the
first agent reply (its scenarios can be recorded alone by naming them on
the command line). `priv/python/launch.json` records what launching an
agent needs from the SDK's registries: the module of each registered tool
and each known model's context window.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_launch_data.py $ACTOR_BOX/priv/python/llm_catalog.json > $ACTOR_BOX/priv/python/launch.json
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_conversations_lifecycle_http.py > $ACTOR_BOX/test/fixtures/conversations_lifecycle_http.json
```

`test/fixtures/conversation_events_http.json` records the Python server
answering the event routes and the event sockets (`/sockets/events`,
`/sockets/session`, every frame of each session and its close) for a store
of conversations with SDK events on disk, damaged files included (see the
script's docstring and docs/conformance.md). About a minute: every socket
read waits for a second of quiet.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_conversation_events_http.py > $ACTOR_BOX/test/fixtures/conversation_events_http.json
```

`priv/python/agent_data.json` is what the agent needs from the SDK to run:
the system prompt template's sections and model variants, every tool's
declaration (system prompt event entry, Chat Completions function, prompt
guidance), the built-in tools, the delegation tools as a scoped profile
launch declares them, the skill sections' texts (repository context,
available skills, keyword knowledge), and the model features the SDK computes for
the catalog's verified models and an unknown OpenAI-compatible one.
`test/fixtures/agent_run_http.json` records the Python server running agent
turns against a scripted fake OpenAI-compatible model (every answer,
frame, file change and LLM request; see the script's docstring and
docs/conformance.md, "F05"), tool calls included, the terminal among them
(in tmux, as Python runs it where tmux is installed). About four and a
half minutes (the terminal's soft timeout waits 30 seconds). It replays on
any machine: the recorder pins its umask (022) and records a file created
with the default mode as `"{0o666-umask}"`, which the replay matches with
its own umask's default; each scenario runs in the same fixed directory
on both sides, `/tmp/actor-box-qa-run` (made afresh per scenario, not
under TMPDIR; an flock on `/tmp/actor-box-qa-run.lock` keeps a recording
and a replay on one machine apart), so outputs, where a long one is cut
and saved outputs' `terminal_output_<sha8>.txt` names are the same
everywhere; with the same environment on both sides (an empty executable `{root}/bin/python` first on PATH, so the
interpreter the terminal's prompt reports, part of the text a long output
is cut from, is `{root}/bin/python`; HOME `{root}/home`, where only the
skills scenario puts user skills (the recorder points the SDK's
import-time user skill directories at the scenario's root, and its
default LLM profile store at the scenario's `persist/profiles`, which
`switch_llm` lists); a
C.UTF-8 locale; no TMUX or CDPATH); no terminal command prints a host's
own text (a command-not-found message, versions, system files). Two
recordings on one machine are byte-identical. The automatic-title scenarios
answer the title request (told apart by its system prompt) from a script
of their own, `title_llm`, and record it under `title_requests`.
`test/fixtures/terminal_bash_cases.json` records what the terminal's
command helpers (tree-sitter-bash) make of 57 commands: the statements a
multi-line input is refused as, the escaped text, the heredoc boundary,
and the PS1 prompt.

The tools' own outputs come from the tools directly:
`test/fixtures/file_editor_cases.json` is openhands-tools' file editor run
on small cases (each case's files, its actions on one editor, every
observation and the files left behind, plus byte chunks with binaryornot's
verdict), each case in the fixed root `/tmp/actor-box-qa-fe` (the replay
uses the same one, so a cut path reads the same on every host; both
hold an flock on `/tmp/actor-box-qa-fe.lock`, so runs wait for each other);
`lib/actor_box/tools/binary_check.ex` is binaryornot's decision
tree, extension and signature lists translated; and
`lib/actor_box/tools/cjk_codecs.ex` holds Python's CJK codecs (gb2312,
big5, shift_jis, euc-jp, euc-kr) as bit tables, which the tree's features
ask about.

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_agent_data.py $ACTOR_BOX/priv/python/llm_catalog.json > $ACTOR_BOX/priv/python/agent_data.json
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_agent_run_http.py > $ACTOR_BOX/test/fixtures/agent_run_http.json
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_file_editor.py > $ACTOR_BOX/test/fixtures/file_editor_cases.json
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_terminal_bash.py > $ACTOR_BOX/test/fixtures/terminal_bash_cases.json
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_binaryornot.py > $ACTOR_BOX/lib/actor_box/tools/binary_check.ex
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_cjk_codecs.py > $ACTOR_BOX/lib/actor_box/tools/cjk_codecs.ex
```

## Skills

`test/fixtures/skills_yaml.json`, `skills_load.json` and
`skills_public.json` record the SDK's skill loading on fixed inputs (see
the docstring of `gen_skills.py`): frontmatter YAML as PyYAML reads it,
skill trees under `/tmp/actor-box-qa-skills`, and the public extensions
repository at a fixed commit (a clone at
`/tmp/actor-box-qa-skills-extensions`; the public test is skipped without
it).

```sh
cd /tmp
OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_skills.py $ACTOR_BOX/test/fixtures
```

## Cross-check

The cross-checks, the Python server's `FileSettingsStore` loading a
`settings.json` that actor-box wrote (`check_settings_store.py`), and the
Python server answering the conversation reads on the same directory as
actor-box (`check_conversations_reads.py`), and the Python server taking
turns with actor-box creating, patching, archiving and deleting on one
directory (`check_conversations_lifecycle.py`), and the Python server
reading the events and socket replays of a directory actor-box and it
both appended to (`check_conversation_events.py`), and a fresh recording
of the file routes, the bash routes and the skills routes replayed on
actor-box (`gen_files_http.py`, `gen_bash_http.py`, `gen_skills_http.py`), run as the
tests tagged `:python`:

```sh
ACTOR_BOX_PYTHON=$AGENT_SERVER/.venv/bin/python mix test --only python
```

## Contract files

`priv/contract/openapi.json` is the document a fully loaded Python server
serves (FastAPI builds it on the first request; the script waits for the
tool preload first), without its `servers` entry. `priv/contract/routes.json`
is the local-mode route table in registration order. `reader_routes.txt`
is copied from the checkout. Check out the commit OpenHands Experimental
pins (`config/defaults.json`, `agentServerSource.ref`) first.

`gen_contract.py` needs Chromium where the Python browser tool finds it (on
the `PATH`, in the standard install locations, or in a Playwright browser
cache such as `PLAYWRIGHT_BROWSERS_PATH`): the server's tool preload starts the
browser tool, and when that fails the server carries on with a smaller
document (579 schemas instead of 636 at `99d282b`). The script then exits 1
and prints nothing. Write each file next to its destination and rename it
only after the script succeeds, so a failed run leaves the old file alone,
stops there and returns its status:

```sh
cd /tmp
C=$ACTOR_BOX/priv/contract
PY="env OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I"
regen() { out=$1; shift; "$@" > "$out.new" || { rm -f "$out.new"; return 1; }; mv "$out.new" "$out"; }
regen $C/openapi.json $PY $ACTOR_BOX/scripts/fixtures/gen_contract.py &&
  regen $C/routes.json $PY $ACTOR_BOX/scripts/fixtures/gen_routes.py &&
  cp $AGENT_SERVER/tests/agent_server/reader_routes.txt $C/
```

Every other fixture in this folder regenerates the same at `99d282b`, apart
from its random values (ids, Fernet tokens, times, temporary paths).

## Store locks

`store_lock.py` records nothing: the `:python` tests in
`test/actor_box/file_lock_test.exs` run it live, to hold a store's lock
with the SDK's `filelock.FileLock` and to try each SDK store's own
`_acquire_lock` while actor-box holds the lock:

```sh
ACTOR_BOX_PYTHON=$AGENT_SERVER/.venv/bin/python mix test --only python
```
