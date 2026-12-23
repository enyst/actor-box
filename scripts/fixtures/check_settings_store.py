"""Cross-check: the Python server's FileSettingsStore reads a settings.json
that actor-box wrote.

  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/check_settings_store.py DIR KEY [PREVIOUS_KEY ...]

Prints JSON: the file's mode, load_existing(strict=True)'s plaintext dump
(or the reason it refused), and the bytes Python itself writes for that
settings saved without a cipher. The ExUnit test tagged :python runs it.
"""

import json
import sys
import tempfile
from pathlib import Path

from openhands.agent_server.persistence.store import (
    FileSettingsStore,
    SettingsFileUnreadableError,
)
from openhands.sdk.utils.cipher import Cipher
from openhands.sdk.utils.pydantic_secrets import client_context

directory, key, *previous = sys.argv[1:]
store = FileSettingsStore(directory, cipher=Cipher(key, previous))
out = {"mode": oct(Path(directory, "settings.json").stat().st_mode & 0o777)}
try:
    settings = store.load_existing(strict=True)
    out["load_existing"] = settings.model_dump(mode="json", context=client_context("plaintext"))
    with tempfile.TemporaryDirectory() as tmp:
        FileSettingsStore(tmp).save(settings)
        out["plaintext_save"] = Path(tmp, "settings.json").read_text(encoding="utf-8")
except SettingsFileUnreadableError as e:
    out["load_existing"] = {"unreadable": e.reason}

json.dump(out, sys.stdout, ensure_ascii=False)
print()
