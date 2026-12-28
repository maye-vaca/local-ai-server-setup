"""Run backend regressions with a disposable database, never live chat data."""

import os
import secrets
import sys
import tempfile
import unittest


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="local-ai-webui-tests-") as directory:
        os.environ.update(
            LIFECYCLE_TEST_DATABASE="1",
            DATABASE_URL=f"sqlite:///{directory}/lifecycle.db",
            DATA_DIR=directory,
            OFFLINE_MODE="true",
            HF_HUB_OFFLINE="1",
            WEBUI_SECRET_KEY=secrets.token_urlsafe(48),
            ENABLE_PERSISTENT_CONFIG="false",
            WEBUI_COMPACTION_SOURCE="/app/backend/open_webui/utils/context_compaction.py",
            PYTHONPATH="/app/backend",
        )
        sys.path.insert(0, "/app/backend")
        suite = unittest.defaultTestLoader.discover("/opt/local-ai-tests", pattern="test_*.py")
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        if result.testsRun == 0 or result.skipped:
            raise SystemExit("Required regression tests were missing or skipped.")
        raise SystemExit(0 if result.wasSuccessful() else 1)
