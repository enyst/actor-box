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


from openhands.agent_server.persistence import models as persisted
from openhands.agent_server.persistence.models import PersistedSettings, Secrets
from openhands.sdk.settings.api_models import MCPServerPatch, SecretCreateRequest
from openhands.agent_server.llm_router import SubscriptionDevicePollRequest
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
from openhands.sdk.conversation.state import ConversationState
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


def visit_type(tp):
    if inspect.isclass(tp) and issubclass(tp, BaseModel):
        visit(tp)
    for arg in typing.get_args(tp):
        visit_type(arg)


def visit(cls):
    if cls.__name__ in classes:
        return
    classes[cls.__name__] = cls
    for sub in cls.__subclasses__():
        visit(sub)
    for field in cls.model_fields.values():
        visit_type(field.annotation)


visit(PersistedSettings)
for extra in EXTRA_ROOTS:
    visit(extra)

missing = sorted(set(defs) - set(classes) - {
    "HookType",
    "SecretSource",
    "CondenserBase",
    "TraceMetadataValue",
    "ConversationExecutionStatus",
    "ConversationRuntimeStatus",
    "SecurityRisk",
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
    fields = list(cls.model_fields)
    exclude = [f for f, info in cls.model_fields.items() if info.exclude]
    # Field(exclude_if=lambda value: value is None): left out of a dump
    # when None. No other exclude_if is known.
    exclude_if_none = []
    for f, info in cls.model_fields.items():
        if info.exclude_if is not None:
            if info.exclude_if(None) is not True or info.exclude_if("x") is not False:
                raise SystemExit(f"{name}.{f}: unknown exclude_if")
            exclude_if_none.append(f)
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
    "kind_bases": dict(sorted(kind_bases.items())),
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
