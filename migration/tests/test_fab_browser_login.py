"""Offline integration checks against the pinned Fabric CLI."""

from __future__ import annotations

import contextlib
import io
import os
import sys
import tempfile
import unittest
from importlib.metadata import version
from pathlib import Path
from unittest import mock

from scripts import fab_browser_login


class BrowserLoginTests(unittest.TestCase):
    tenant_id = "11111111-1111-1111-1111-111111111111"

    @classmethod
    def setUpClass(cls) -> None:
        cls.home = tempfile.TemporaryDirectory(prefix="fabric-browser-test-")
        cls.addClassCleanup(cls.home.cleanup)
        environment = {
            key: value for key, value in os.environ.items() if not key.startswith("FAB_")
        }
        environment.update(HOME=cls.home.name, USERPROFILE=cls.home.name)
        environment_patch = mock.patch.dict(os.environ, environment, clear=True)
        environment_patch.start()
        cls.addClassCleanup(environment_patch.stop)

        import requests

        network_guard = mock.patch.object(
            requests.sessions.Session,
            "request",
            side_effect=AssertionError("Network access is forbidden in offline tests."),
        )
        network_guard.start()
        cls.addClassCleanup(network_guard.stop)

        from fabric_cli.core import fab_constant, fab_state_config
        from fabric_cli.core.fab_auth import FabAuth
        from fabric_cli.core.fab_context import Context

        cls.constants = fab_constant
        cls.config = fab_state_config
        cls.auth = FabAuth()
        cls.context = Context()

    def setUp(self) -> None:
        self.stack = contextlib.ExitStack()
        self.addCleanup(self.stack.close)
        self.stdout = io.StringIO()
        self.stderr = io.StringIO()
        self.stack.enter_context(contextlib.redirect_stdout(self.stdout))
        self.stack.enter_context(contextlib.redirect_stderr(self.stderr))
        self.stack.enter_context(
            mock.patch.object(
                sys, "argv", ["fab_browser_login.py", "--tenant", self.tenant_id]
            )
        )
        self.tokens = self.stack.enter_context(
            mock.patch.object(self.auth, "get_access_token", return_value="test-token")
        )
        self.broker = self.stack.enter_context(
            mock.patch.object(fab_browser_login, "disable_msal_broker")
        )
        self.cleanup = self.stack.enter_context(
            mock.patch.object(
                self.context,
                "cleanup_context_files",
                wraps=self.context.cleanup_context_files,
            )
        )
        self.access_mode = self.stack.enter_context(
            mock.patch.object(
                self.auth, "set_access_mode", wraps=self.auth.set_access_mode
            )
        )

    def test_installed_version_matches_the_manifest(self) -> None:
        manifest = Path(__file__).resolve().parents[1] / "requirements-fabric-cli.txt"
        expected = manifest.read_text(encoding="utf-8").strip().split("==")[1]
        self.assertEqual(version("ms-fabric-cli"), expected)

    def test_success_uses_the_real_context_and_auth_apis(self) -> None:
        self.assertEqual(fab_browser_login.main(), fab_browser_login.EXIT_SUCCESS)
        self.cleanup.assert_called_once_with(
            cleanup_all_stale=True, cleanup_current=False
        )
        self.access_mode.assert_called_once_with("user", self.tenant_id)
        self.assertEqual(
            self.tokens.call_args_list,
            [
                mock.call(scope=self.constants.SCOPE_FABRIC_DEFAULT),
                mock.call(scope=self.constants.SCOPE_ONELAKE_DEFAULT),
                mock.call(scope=self.constants.SCOPE_AZURE_DEFAULT),
            ],
        )
        self.broker.assert_called_once_with()
        self.assertIn(f"Signed in to tenant {self.tenant_id}.", self.stdout.getvalue())
        self.assertEqual(self.stderr.getvalue(), "")

    def test_auth_files_stay_in_the_isolated_home(self) -> None:
        expected = Path(self.home.name) / ".config" / "fab"
        self.assertEqual(Path(self.config.config_location()), expected)
        self.assertEqual(Path(self.auth.auth_file).parent, expected)
        self.assertEqual(Path(self.auth.cache_file).parent, expected)

    def test_missing_token_stops_the_remaining_requests(self) -> None:
        self.tokens.side_effect = ["test-token", None]
        self.assertEqual(fab_browser_login.main(), fab_browser_login.EXIT_FAILURE)
        self.assertEqual(self.tokens.call_count, 2)
        self.assertIn("no token was issued", self.stderr.getvalue())
        self.assertNotIn("Signed in to tenant", self.stdout.getvalue())

    def test_auth_error_is_reported(self) -> None:
        self.tokens.side_effect = RuntimeError("Simulated authentication failure")
        self.assertEqual(fab_browser_login.main(), fab_browser_login.EXIT_FAILURE)
        self.assertIn("Simulated authentication failure", self.stderr.getvalue())

    def test_cancellation_is_reported(self) -> None:
        self.tokens.side_effect = KeyboardInterrupt()
        self.assertEqual(fab_browser_login.main(), fab_browser_login.EXIT_INTERRUPT)
        self.assertIn("sign-in was cancelled", self.stderr.getvalue())

    def test_allow_broker_is_respected(self) -> None:
        sys.argv.append("--allow-broker")
        self.assertEqual(fab_browser_login.main(), fab_browser_login.EXIT_SUCCESS)
        self.broker.assert_not_called()


class BrokerTests(unittest.TestCase):
    def test_broker_options_are_disabled_before_msal_initialization(self) -> None:
        import msal

        options: dict[str, object] = {}

        def record_init(instance: object, *args: object, **kwargs: object) -> None:
            options.update(kwargs)

        with mock.patch.object(msal.PublicClientApplication, "__init__", record_init):
            fab_browser_login.disable_msal_broker()
            msal.PublicClientApplication(
                "test-client",
                enable_broker_on_windows=True,
                enable_broker_on_mac=True,
            )
        self.assertIs(options["enable_broker_on_windows"], False)
        self.assertIs(options["enable_broker_on_mac"], False)


if __name__ == "__main__":
    unittest.main()
