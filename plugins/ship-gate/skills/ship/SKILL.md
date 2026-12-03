---
name: ship
description: Renamed. Ship Gate's ship command is now /ship-gate:shipgate (v0.5.8). This stub only tells the user the new name.
disable-model-invocation: true
---

# Renamed: use /ship-gate:shipgate

Ship Gate's command was renamed in v0.5.8. Claude Code now has its own built-in `/ship`, which opens a pull
request. Ship Gate's command runs the gates and pushes the protected branch, so it needed its own name.

Do nothing else. Run no gates and no commands. Tell the user, in one line:
"Ship Gate's command is now `/ship-gate:shipgate`. Run it with the same arguments: $ARGUMENTS"
