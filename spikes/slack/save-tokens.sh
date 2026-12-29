#!/bin/bash
set -euo pipefail
echo "Paste the User OAuth Token (starts with xoxp-). Nothing will show while you paste."
security add-generic-password -U -s local.limytodo.slacktest -a user -w
echo "Paste the App-Level Token (starts with xapp-)."
security add-generic-password -U -s local.limytodo.slacktest -a app -w
echo "Saved in your login Keychain."
