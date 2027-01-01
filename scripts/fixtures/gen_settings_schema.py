"""The settings models as data, for ActorBox.Settings.Model.

Writes the validation JSON schema of ``PersistedSettings`` (descriptions and
UI metadata dropped, key order kept) and, for every model in it, what the
schema cannot say: which fields a dump leaves out, computed fields, the
``extra`` policy, ``SecretField`` options, ``default_factory`` values and the
compact MCP serializer. Plus the constants the ported migrations need.

Run with the agent-server's venv:
  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/gen_settings_schema.py > $ACTOR_BOX/priv/python/settings_models.json
"""

import datetime
import time
import inspect
import re
import json
import sys
import typing
import uuid
from importlib.metadata import version

import pydantic
from pydantic import BaseModel, TypeAdapter
from pydantic.json_schema import GenerateJsonSchema, SkipJsonSchema


# SkipJsonSchema hides a union branch from the published schema
# (LLM.reasoning_effort's free-form str), but validation still takes it.
# Show it here: patched before the models are imported, since their core
# schemas capture the method when they are built.
def _show_skipped(self, core_schema, handler):
    return handler(core_schema)


SkipJsonSchema.__get_pydantic_json_schema__ = _show_skipped


class ValidationSchema(GenerateJsonSchema):
    """A callable field (LLM.retry_listener) as a marker no JSON satisfies."""

    def callable_schema(self, schema):
        return {"x-callable": True}

    # ToolDefinition.executor (in a SystemPromptEvent's tools): an object
    # no JSON is, marked the same way.
    def is_instance_schema(self, schema):
        return {"x-callable": True}


# The server's own imports first: every Action, Observation and Event
# subclass it registers (tools, server events) is then a branch of the
# `kind` unions, as when the server validates an event file.
import openhands.agent_server.api  # noqa: F401
from openhands.agent_server.persistence import models as persisted
from openhands.agent_server.persistence.models import PersistedSettings, Secrets
from openhands.sdk.settings.api_models import MCPServerPatch, SecretCreateRequest
from openhands.agent_server.llm_router import SubscriptionDevicePollRequest
from openhands.agent_server.mcp_router import MCPTestRequest
from openhands.agent_server.models import ForkConversationRequest, StartChildConversationRequest
from openhands.agent_server.profiles_router import (
    RenameProfileRequest,
    SaveProfileRequest,
    ValidateProfileRequest,
)
from openhands.agent_server.agent_profiles_router import RenameAgentProfileRequest
from openhands.agent_server.meta_profiles_router import MetaProfileInfo
from openhands.agent_server.persistence.models import PersistedWorkspaces
from openhands.agent_server.models import (
    ConversationInfo,
    ConversationPage,
    StoredConversation,
    UpdateConversationRequest,
)
from openhands.sdk.conversation.request import StartConversationRequest
from openhands.agent_server.hooks_router import HooksRequest, HooksResponse
from openhands.agent_server.models import AskUserAnswerRequest, ReactionRequest, ConfirmationResponseRequest, SetConfirmationPolicyRequest, SetSecurityAnalyzerRequest
from openhands.agent_server.models import AddMCPServersRequest, AddModelRouterRouteRequest, StartGoalRequest, UpdateSecretsRequest
from openhands.agent_server.intelligent_ui_router import IntelligentUIUpdate
from openhands.agent_server.persistence.models import PersistedProjects
from openhands.agent_server.projects_router import CreateProjectRequest, ResolveConversationRequest, UpdateProjectRequest, WriteMemoryRequest, SaveConversationArtifactRequest, SetArtifactChannelRequest, NewCommentRequest
from openhands.agent_server.project_comments import ArtifactComment
from openhands.agent_server.project_artifacts import ProjectArtifact
from openhands.agent_server.channels_router import CreateChannelRequest
from openhands.sdk.llm.router import RouterLLM
from openhands.sdk.llm.router.state import ModelRouterStatus, ModelRouterUpdateRequest
from openhands.sdk.conversation.state import ConversationState
from openhands.sdk.event import Event
from openhands.sdk.utils import utc_now
from openhands.agent_server.workspaces_router import (
    AddWorkspaceParentsRequest,
    AddWorkspacesRequest,
)
from openhands.agent_server.provider_connections_router import (
    ProviderConnectionCreateRequest,
    ProviderConnectionUpdateRequest,
)
from openhands.sdk.llm.provider_connection_store import PersistedProviderConnections
from openhands.sdk.llm.utils.verified_models import VERIFIED_MODELS
from openhands.sdk.profiles import ACPAgentProfile, AgentProfileInfo, OpenHandsAgentProfile
from openhands.sdk.profiles.agent_profile import AGENT_PROFILE_SCHEMA_VERSION
from openhands.sdk.tool.builtins import BUILT_IN_TOOLS_WITH_PARAMS
from openhands.sdk.mcp.config import MCPServer, _MCPBaseModel
from openhands.sdk.settings import model as settings_model
from openhands.sdk.tool import defaults as tool_defaults
from openhands.sdk.tool.builtins import BUILT_IN_TOOL_CLASSES
from openhands.sdk.utils import pydantic_secrets
from openhands.sdk.utils.cipher import FERNET_TOKEN_PREFIX
from openhands.sdk.utils.pydantic_secrets import SecretField, _shape, client_context
from openhands.sdk.utils.redact import is_secret_key
from openhands.sdk.utils.models import _get_checked_concrete_subclasses

# Keys that only describe a schema; dropped so the file stays small.
DROP = {
    "description",
    "title",
    "examples",
    "openhands_settings",
    "openhands_settings_section",
    "acp_compatible",
    "deprecated",
}


def clean(node):
    if isinstance(node, dict):
        out = {}
        for key, value in node.items():
            if key in DROP:
                continue
            if key in ("properties", "$defs"):
                out[key] = {name: clean(sub) for name, sub in value.items()}
            elif key in ("default", "const", "enum"):
                out[key] = value
            else:
                out[key] = clean(value)
        return out
    if isinstance(node, list):
        return [clean(item) for item in node]
    return node


schema = PersistedSettings.model_json_schema(mode="validation", schema_generator=ValidationSchema)
defs = schema["$defs"]

# The request bodies of the settings, profile, provider-connection and
# subscription routes, the secrets file and the provider-connections file,
# the agent profiles and the agent- and meta-profile summaries, the
# workspaces file and the workspaces routes' request bodies, a
# conversation's meta.json (StoredConversation) and base_state.json
# (ConversationState), the conversation routes' request bodies
# (StartConversationRequest, UpdateConversationRequest) and answers, validated
# with the same engine: their schemas join $defs under their class
# names.
EXTRA_ROOTS = (
    MCPServerPatch,
    SecretCreateRequest,
    Secrets,
    SaveProfileRequest,
    ValidateProfileRequest,
    RenameProfileRequest,
    ProviderConnectionCreateRequest,
    ProviderConnectionUpdateRequest,
    PersistedProviderConnections,
    SubscriptionDevicePollRequest,
    OpenHandsAgentProfile,
    ACPAgentProfile,
    RenameAgentProfileRequest,
    AgentProfileInfo,
    MetaProfileInfo,
    PersistedWorkspaces,
    AddWorkspacesRequest,
    AddWorkspaceParentsRequest,
    StoredConversation,
    ConversationState,
    ConversationInfo,
    ConversationPage,
    StartConversationRequest,
    UpdateConversationRequest,
    AskUserAnswerRequest,
    ReactionRequest,
    # POST /api/conversations/{id}/fork.
    ForkConversationRequest,
    # POST /api/hooks.
    HooksRequest,
    HooksResponse,
    ConfirmationResponseRequest,
    SetConfirmationPolicyRequest,
    SetSecurityAnalyzerRequest,
    MCPTestRequest,
    # The model-router routes; a RouterLLM is what an agent's `llm` with
    # `llms_for_routing` validates as (AgentBase._validate_system_prompt_fields).
    AddModelRouterRouteRequest,
    AddMCPServersRequest,
    ModelRouterUpdateRequest,
    ModelRouterStatus,
    RouterLLM,
    UpdateSecretsRequest,
    # PATCH /api/settings/intelligent-ui.
    IntelligentUIUpdate,
    # POST /api/conversations/{id}/goal.
    StartGoalRequest,
    # The Projects routes and projects.json.
    PersistedProjects,
    CreateProjectRequest,
    UpdateProjectRequest,
    ResolveConversationRequest,
    WriteMemoryRequest,
    ProjectArtifact,
    SaveConversationArtifactRequest,
    SetArtifactChannelRequest,
    CreateChannelRequest,
    NewCommentRequest,
    ArtifactComment,
    # POST /api/conversations/{id}/children.
    StartChildConversationRequest,
)
for extra in EXTRA_ROOTS:
    extra_schema = extra.model_json_schema(mode="validation", schema_generator=ValidationSchema)
    for name, sub in extra_schema.pop("$defs", {}).items():
        if defs.setdefault(name, sub) != sub:
            raise SystemExit(f"{extra.__name__}: $defs {name} differs from PersistedSettings'")
    if extra.__name__ in defs:
        raise SystemExit(f"{extra.__name__} is already in $defs")
    defs[extra.__name__] = extra_schema

# Every model class reachable from PersistedSettings, by its $defs name.
classes: dict[str, type[BaseModel]] = {}


def visit(cls, into=classes):
    if cls in into.values():
        return
    # Two classes of one name in the same schema: pydantic names their defs
    # after their modules (see event_def_name).
    into[cls.__name__ if cls.__name__ not in into else f"{cls.__name__}@{cls.__module__}"] = cls
    for sub in cls.__subclasses__():
        visit(sub, into)
    for field in cls.model_fields.values():
        visit_type_into(field.annotation, into)


def visit_type_into(tp, into):
    if inspect.isclass(tp) and issubclass(tp, BaseModel):
        visit(tp, into)
    for arg in typing.get_args(tp):
        visit_type_into(arg, into)


visit(PersistedSettings)
for extra in EXTRA_ROOTS:
    visit(extra)

# The events (`Event`, the union of every event class, for the event log
# and the event routes), from their own schema: a few of their models share
# a class name with a settings model (`mcp.types.Tool`, in a system
# prompt's MCP tools, and the SDK's `Tool`). Those join `$defs` under the
# name with their module appended, `Tool__mcp.types`, their references
# rewritten.
event_schema = Event.model_json_schema(mode="validation", schema_generator=ValidationSchema)
event_defs = event_schema.pop("$defs")
visited: dict[str, type[BaseModel]] = {}
visit(Event, visited)


def event_def_name(cls):
    """The $defs name pydantic gives `cls` in the Event schema: its class
    name, or for a name two classes share, the module-qualified name."""
    if cls.__name__ in event_defs:
        twins = [c for c in visited.values() if c.__name__ == cls.__name__]
        if len(twins) == 1:
            return cls.__name__
    flat = re.sub(r"[._]", "", cls.__module__)
    for name in event_defs:
        prefix, _, last = name.rpartition("__")
        if last == cls.__name__ and prefix and re.sub("_", "", prefix) == flat:
            return name
    return None


event_classes = {
    name: cls for cls in visited.values() if (name := event_def_name(cls)) is not None
}
renames = {}
for name, sub in event_defs.items():
    if name in defs and defs[name] != sub:
        cls = event_classes[name]
        renames[name] = f"{name}__{cls.__module__}"
        if renames[name] in defs:
            raise SystemExit(f"Event: {renames[name]} is already in $defs")
    elif name in classes and name in event_classes and classes[name] is not event_classes[name]:
        raise SystemExit(f"Event: class {name} differs with the same schema")
event_text = json.dumps({"defs": event_defs, "root": event_schema})
for name, new_name in renames.items():
    event_text = event_text.replace(f'"#/$defs/{name}"', f'"#/$defs/{new_name}"')
renamed = json.loads(event_text)
for name, sub in renamed["defs"].items():
    name = renames.get(name, name)
    defs.setdefault(name, sub)
for name, cls in event_classes.items():
    classes.setdefault(renames.get(name, name), cls)
classes["Event"] = Event
defs["Event"] = renamed["root"]

missing = sorted(set(defs) - set(classes) - {
    "HookType",
    "SecretSource",
    "CondenserBase",
    "TraceMetadataValue",
    "ConversationExecutionStatus",
    "ConversationRuntimeStatus",
    "SecurityRisk",
    "FailureKind",
    "ResponseSchema",
})
if missing:
    raise SystemExit(f"no model class for $defs {missing}")

PLAINTEXT = client_context("plaintext")


def factory_value(cls, name, field):
    """A default_factory's value as the input that validates to it (models
    dumped with only the fields set explicitly, so their own factories run
    again), or a marker for a clock or uuid4 factory."""
    adapter = TypeAdapter(field.annotation)
    if field.default_factory is uuid.uuid4:
        return {"$factory": "uuid4"}
    if field.default_factory is time.time:
        return {"$factory": "time"}
    if field.default_factory is utc_now:
        return {"$factory": "utcnow"}
    first = field.default_factory()
    if isinstance(first, datetime.datetime):
        return {"$factory": "now"}
    # Event.id and Event.timestamp: `str(uuid.uuid4())` and
    # `datetime.now().isoformat()`, from lambdas.
    if isinstance(first, str):
        try:
            uuid.UUID(first)
            if str(uuid.UUID(first)) == first:
                return {"$factory": "uuid4_str"}
        except ValueError:
            pass
        try:
            if datetime.datetime.fromisoformat(first).tzinfo is None:
                return {"$factory": "now_isoformat"}
        except ValueError:
            pass

    def dump(value):
        return adapter.dump_python(value, mode="json", context=PLAINTEXT, exclude_unset=True)

    a = dump(first)
    b = dump(field.default_factory())
    if a != b:
        raise SystemExit(f"{cls.__name__}.{name}: default_factory is not deterministic")
    return a


def secret_options(field):
    for meta in field.metadata:
        if isinstance(meta, SecretField):
            shape = _shape(field.annotation)
            keys = meta.secret_keys
            if keys not in (None, is_secret_key):
                raise SystemExit(f"unknown secret_keys predicate {keys}")
            return {
                "undecryptable": meta.undecryptable,
                "keep_unusable": meta.keep_unusable,
                "secret_keys": None if keys is None else "is_secret_key",
                "redact_as_text": meta.redact_as_text,
                "from_client": meta.from_client,
                "map": shape.is_map,
                "as_text": shape.as_text,
            }
    return None


models = {}
for name in sorted(classes):
    cls = classes[name]
    if name not in defs and name not in ("PersistedSettings",):
        continue
    aliases = {f: info.alias for f, info in cls.model_fields.items() if info.alias not in (None, f)}
    # A schema that reports a defaulted field as required (HookDefinition's
    # `command`, for clients): validation goes by the model's default.
    sub = defs.get(name)
    if sub is not None:
        for f, info in cls.model_fields.items():
            key = info.alias or f
            if key in sub.get("required", []) and not info.is_required():
                sub["required"] = [r for r in sub["required"] if r != key]
                if not sub["required"]:
                    del sub["required"]
                sub["properties"][key]["default"] = info.get_default(call_default_factory=True)
                print(f"{name}.{f}: required in the schema, defaulted in the model", file=sys.stderr)
    fields = list(cls.model_fields)
    exclude = [f for f, info in cls.model_fields.items() if info.exclude]
    # Field(exclude_if=lambda value: value is None): left out of a dump
    # when None. No other exclude_if is known.
    # Field(exclude_if=lambda value: not value): left out when falsy (an
    # empty list, string or dict, None, 0, False).
    exclude_if_none = []
    exclude_if_falsy = []
    for f, info in cls.model_fields.items():
        if info.exclude_if is not None:
            if info.exclude_if(None) is not True or info.exclude_if("x") is not False:
                raise SystemExit(f"{name}.{f}: unknown exclude_if")
            falsy = [info.exclude_if(v) for v in ((), [], "", {}, 0, False)]
            if all(falsy):
                exclude_if_falsy.append(f)
            elif not any(falsy):
                exclude_if_none.append(f)
            else:
                raise SystemExit(f"{name}.{f}: unknown exclude_if")
    secrets = {}
    factories = {}
    for f, info in cls.model_fields.items():
        options = secret_options(info)
        if options:
            secrets[f] = options
        if info.default_factory is not None:
            if info.default_factory_takes_validated_data:
                raise SystemExit(f"{name}.{f}: default_factory takes data")
            factories[f] = factory_value(cls, f, info)
    models[name] = {
        "fields": fields,
        "aliases": aliases,
        "exclude": exclude,
        "exclude_if_none": exclude_if_none,
        "exclude_if_falsy": exclude_if_falsy,
        "computed": list(cls.model_computed_fields),
        "extra": cls.model_config.get("extra") or "ignore",
        "secrets": secrets,
        "factories": factories,
        "compact": issubclass(cls, _MCPBaseModel),
        # populate_by_name: a field is also read under its own name when its
        # alias is absent.
        "by_name": bool(
            cls.model_config.get("validate_by_name") or cls.model_config.get("populate_by_name")
        ),
    }

# The SDK's DiscriminatedUnionMixin bases: their `kind` names the subclass,
# and their errors print the base's qualified name.
kind_bases = {}
for name, sub in defs.items():
    discriminator = sub.get("discriminator") or {}
    if discriminator.get("propertyName") == "kind" and any(
        "-Input__" in key for key in discriminator.get("mapping", {})
    ):
        cls = classes[name]
        kind_bases[name] = f"{cls.__module__}.{cls.__qualname__}"

constants = {
    "persisted_settings_schema_version": persisted.PERSISTED_SETTINGS_SCHEMA_VERSION,
    "agent_settings_schema_version": settings_model.AGENT_SETTINGS_SCHEMA_VERSION,
    "conversation_settings_schema_version": settings_model.CONVERSATION_SETTINGS_SCHEMA_VERSION,
    "redacted_secret_value": pydantic_secrets.REDACTED_SECRET_VALUE,
    "fernet_token_prefix": FERNET_TOKEN_PREFIX,
    "verified_openhands_models": sorted(VERIFIED_MODELS["openhands"]),
    "builtin_tools": {cls_name: tool.name for cls_name, tool in BUILT_IN_TOOL_CLASSES.items()},
    "default_exec_tool_names": list(tool_defaults.DEFAULT_EXEC_TOOL_NAMES),
    "sub_agent_tool_name": tool_defaults.SUB_AGENT_TOOL_NAME,
    "switch_llm_tool_name": tool_defaults.SWITCH_LLM_TOOL_NAME,
    "browser_tool_name": tool_defaults.BROWSER_TOOL_NAME,
    "mcp_server_fields": list(MCPServer.model_fields),
    "agent_profile_schema_version": AGENT_PROFILE_SCHEMA_VERSION,
    "builtin_tools_with_params": sorted(BUILT_IN_TOOLS_WITH_PARAMS),
    "workspaces_schema_version": persisted.WORKSPACES_SCHEMA_VERSION,
    "projects_schema_version": persisted.PROJECTS_SCHEMA_VERSION,
    "kind_bases": dict(sorted(kind_bases.items())),
    # The kinds as an unknown kind's error lists them: sorted by module and
    # qualified name (`get_known_concrete_subclasses`).
    "kind_orders": {
        name: list(_get_checked_concrete_subclasses(classes[name]))
        for name in sorted(kind_bases)
    },
    # ToolDefinition's computed `title` falls back to the class's `name`.
    "tool_names": {
        name: cls.name
        for name, cls in sorted(classes.items())
        if isinstance(getattr(cls, "name", None), str) and "title" in cls.model_computed_fields
    },
    # Each event kind's class path, which the events search's `kind`
    # filter also accepts.
    "event_classes": {
        ref.rpartition("/")[2]: f"{classes[ref.rpartition('/')[2]].__module__}.{ref.rpartition('/')[2]}"
        for ref in sorted(o["$ref"] for o in defs["Event"]["oneOf"])
    },
}

json.dump(
    {
        "generated_from": {
            "pydantic": pydantic.VERSION,
            "openhands-sdk": version("openhands-sdk"),
            "openhands-agent-server": version("openhands-agent-server"),
        },
        "root": "PersistedSettings",
        "constants": constants,
        "models": models,
        "schema": clean(schema),
    },
    sys.stdout,
    ensure_ascii=False,
    indent=1,
)
print()
