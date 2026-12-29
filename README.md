# limy-todo

A personal todo app for the Mac menu bar. One list for Linear issues, Slack requests, meetings and your own todos.

**Status:** early. The menu bar app stores your own todos, shows your Linear issues from the current cycle or without a cycle and lets you tick off the ones assigned to you, and shows today's meetings from the Mac's calendars with reminders. Slack is not connected yet.

## App

Needs macOS 26, the Swift Command Line Tools with the macOS 26.5 SDK, `brew install postgresql@18`, and a code signing certificate named "Limy Todo Local" in your login Keychain.

- `scripts/test.sh` runs the tests against a throwaway Postgres.
- `scripts/install.sh` builds the app, installs it in `~/Applications`, and starts it at login with its own private Postgres. That database has no network port.
- `scripts/uninstall.sh` removes the app and keeps your todos.

## Mockup

Open `mockup/index.html` in a browser. All data in it is made up, and nothing is connected.

- Click a row to see its details and actions.
- With a row focused: arrow keys move, `D` marks it done, `N` marks it not relevant, `Esc` closes.
- Use the side window to play situations such as a new Slack request, a meeting reminder or a source that stopped syncing.
