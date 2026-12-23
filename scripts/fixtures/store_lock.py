"""Cross-check: actor-box's store locks and the SDK's FileLock exclude each other.

  cd /tmp
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/store_lock.py hold LOCK_FILE
  OPENHANDS_SUPPRESS_BANNER=1 $AGENT_SERVER/.venv/bin/python -I $ACTOR_BOX/scripts/fixtures/store_lock.py try STORE PROFILE_DIR TIMEOUT

`hold` takes `filelock.FileLock(LOCK_FILE)` (as the SDK's stores construct
it), prints `held` and keeps the lock until its stdin closes or a line
arrives. `try` builds the SDK's own store (`llm`, `agent`, `meta` or
`provider`) on PROFILE_DIR, as the server does, and enters its
`_acquire_lock(timeout=TIMEOUT)`; it prints JSON: `acquired`, or the
`LockTimeout`'s type, client-facing `detail` and `str()`, and the lock file's mode. The ExUnit tests
tagged :python run it.
"""

import json
import os
import sys
from pathlib import Path

from filelock import FileLock


def hold(lock_file: str) -> None:
    with FileLock(lock_file).acquire(timeout=10):
        print("held", flush=True)
        sys.stdin.readline()


def store(kind: str, profile_dir: Path):
    if kind == "llm":
        from openhands.sdk.llm.llm_profile_store import LLMProfileStore

        return LLMProfileStore(profile_dir / "profiles"), ".profiles.lock"
    if kind == "agent":
        from openhands.sdk.profiles.agent_profile_store import AgentProfileStore

        return AgentProfileStore(profile_dir / "agent-profiles"), ".agent-profiles.lock"
    if kind == "meta":
        from openhands.sdk.llm.meta_profile_store import MetaProfileStore

        return MetaProfileStore(profile_dir / "meta-profiles"), ".meta-profiles.lock"
    from openhands.sdk.llm.provider_connection_store import ProviderConnectionStore

    return (
        ProviderConnectionStore(profile_dir / "provider-connections"),
        ".provider-connections.lock",
    )


def attempt(kind: str, profile_dir: str, timeout: str) -> None:
    instance, lock_name = store(kind, Path(profile_dir))
    out = {}
    try:
        with instance._acquire_lock(timeout=float(timeout)):
            out["result"] = "acquired"
    except TimeoutError as exc:
        out["result"] = type(exc).__name__
        out["detail"] = getattr(exc, "detail", None)
        out["message"] = str(exc)
    mode = os.stat(instance.base_dir / lock_name).st_mode & 0o777
    out["mode"] = oct(mode)
    print(json.dumps(out))


if __name__ == "__main__":
    if sys.argv[1] == "hold":
        hold(sys.argv[2])
    else:
        attempt(*sys.argv[2:5])
