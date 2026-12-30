# limy-todo

A personal todo app for the Mac menu bar. One list for Linear issues, Slack requests, meetings and your own todos.

**Status:** early. The menu bar app stores your own todos, shows your Linear issues from the current cycle or without a cycle and lets you tick off the ones assigned to you, shows today's meetings from the Mac's calendars with reminders, and lists Slack messages you mark with an emoji together with Slack's own to-dos. It can also look for requests in your Slack messages and suggest them as todos.

## App

Needs macOS 26, the Swift Command Line Tools with the macOS 26.5 SDK, `brew install postgresql@18`, and a code signing certificate named "Limy Todo Local" in your login Keychain.

- `scripts/test.sh` runs the tests against a throwaway Postgres.
- `scripts/install.sh` builds the app, installs it in `~/Applications`, and starts it at login with its own private Postgres. That database has no network port.
- `scripts/uninstall.sh` removes the app and keeps your todos.

### Slack

1. Create a Slack app from `slack-manifest.yaml` and install it in your workspace.
2. Create an app-level token with the `connections:write` scope.
3. Paste the user token and the app token in the app's settings. They are kept in the macOS Keychain.

React to a message with 📌 to add it to the list. You can pick another emoji in the settings.

#### Finding requests

This is off until you press "Check the last 3 days" in the settings. It needs [Claude Code](https://claude.com/claude-code), logged in on the same Mac.

- Only direct messages, messages that mention you and threads you're in are checked. All other channel messages are ignored, and messages from bots never become todos.
- The messages, a few messages around them in the same conversation or thread, and the senders' names are sent to Claude through your Claude Code login, and use its limits. Passwords and keys that are easy to recognise are hidden first. Check that this fits your company's rules.
- The first check only makes a list for you to answer with yes or no. New requests are added on their own only after you turn that on.
- The text of messages that weren't requests is deleted after 7 days.

## Mockup

Open `mockup/index.html` in a browser. All data in it is made up, and nothing is connected.

- Click a row to see its details and actions.
- With a row focused: arrow keys move, `D` marks it done, `N` marks it not relevant, `Esc` closes.
- Use the side window to play situations such as a new Slack request, a meeting reminder or a source that stopped syncing.
