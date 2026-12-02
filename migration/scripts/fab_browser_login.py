# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.
"""Sign the Fabric CLI in with a web browser without its interactive menu.

``fab auth login`` exposes flags only for service principal and managed identity. With no
credential flags it always renders a ``questionary`` select menu titled "How would you like to
authenticate Fabric CLI?". On Windows that menu is drawn by ``prompt_toolkit``, which reads
keystrokes straight from ``CONIN$`` rather than stdin, so it cannot be answered by a pipe, a
redirected stdin file, or any other scripted input; a launcher that starts the CLI has no way to
choose "Interactive with a web browser" for it.

This helper performs the same work as that menu entry by calling the ``fabric_cli`` package
directly, so a migration run can sign both tenants in unattended apart from the browser itself.
It writes to the same token store (``~/.config/fab``) the CLI uses, so ``fab`` commands that run
afterwards pick the session up normally. The migration launcher scopes ``HOME`` and ``USERPROFILE``
per tenant so these files stay inside the staging run rather than replacing the user's session.
Use the project-local Python environment with the pinned CLI; legacy releases do not provide
the context and authentication APIs called below.

It also turns off the MSAL broker. ``fabric_cli`` builds its ``PublicClientApplication`` with
``enable_broker_on_windows=True``, so when ``pymsalruntime`` is installed sign-in is handled by the
Windows Web Account Manager, which shows a native dialog parented to ``GetConsoleWindow()``. Under
a ConPTY host such as the VS Code integrated terminal that handle belongs to an invisible
pseudo-console window, so the dialog never becomes visible and the call blocks with nothing on
screen. Disabling the broker makes MSAL ignore the window handle and open a real browser instead.
"""

from __future__ import annotations

import argparse
import sys

EXIT_SUCCESS = 0
EXIT_FAILURE = 1
EXIT_ERROR = 2
EXIT_INTERRUPT = 130

ACCESS_MODE_USER = "user"


def create_parser() -> argparse.ArgumentParser:
    """Create and configure the argument parser."""
    parser = argparse.ArgumentParser(
        description="Sign the Fabric CLI in interactively with a web browser."
    )
    parser.add_argument("-t", "--tenant", default=None, help="Tenant ID to sign in to.")
    parser.add_argument(
        "--allow-broker",
        action="store_true",
        help="Keep the Windows broker dialog instead of forcing the browser flow.",
    )
    return parser


def disable_msal_broker() -> None:
    """Make every MSAL client application built from here on use the browser rather than the broker."""
    import msal

    original_init = msal.PublicClientApplication.__init__

    def patched_init(self, *args, **kwargs):
        kwargs["enable_broker_on_windows"] = False
        kwargs["enable_broker_on_mac"] = False
        original_init(self, *args, **kwargs)

    msal.PublicClientApplication.__init__ = patched_init


def main() -> int:
    """Sign in to Fabric with a browser and report the resulting tenant."""
    args = create_parser().parse_args()

    try:
        from fabric_cli.core import fab_constant
        from fabric_cli.core.fab_auth import FabAuth
        from fabric_cli.core.fab_context import Context
        from fabric_cli.utils import fab_mem_store
    except ImportError as error:
        print(f"ERROR: the ms-fabric-cli package is not importable: {error}", file=sys.stderr)
        return EXIT_ERROR

    auth = FabAuth()

    try:
        if not args.allow_broker:
            disable_msal_broker()

        fab_mem_store.clear_caches()
        Context().cleanup_context_files(cleanup_all_stale=True, cleanup_current=False)

        # Switches the store to user auth and, when the tenant differs, clears the old session.
        auth.set_access_mode(ACCESS_MODE_USER, args.tenant)

        scopes = (
            fab_constant.SCOPE_FABRIC_DEFAULT,
            fab_constant.SCOPE_ONELAKE_DEFAULT,
            fab_constant.SCOPE_AZURE_DEFAULT,
        )
        for index, scope in enumerate(scopes):
            if index == 0:
                print("Opening your default browser to sign in. Press Ctrl+C to cancel.", flush=True)

            if auth.get_access_token(scope=scope) is None:
                print(f"ERROR: no token was issued for {scope}.", file=sys.stderr)
                return EXIT_FAILURE

        try:
            Context().context = auth.get_tenant()
        except Exception as error:
            # The context file is a convenience for later commands, not part of sign-in itself.
            print(f"WARNING: could not set the CLI context: {error}", file=sys.stderr)
    except KeyboardInterrupt:
        print("ERROR: sign-in was cancelled.", file=sys.stderr)
        return EXIT_INTERRUPT
    except Exception as error:
        # Any fabric_cli failure is reported to the caller as output plus a non-zero exit code.
        print(f"ERROR: {error}", file=sys.stderr)
        return EXIT_FAILURE

    print(f"Signed in to tenant {auth.get_tenant_id()}.")
    return EXIT_SUCCESS


if __name__ == "__main__":
    sys.exit(main())
