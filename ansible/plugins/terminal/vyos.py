"""VyOS terminal plugin with the bracketed-paste fix from upstream `main`.

VyOS 2026.11 answers every command with ESC[?2004l (readline's bracketed
paste) in front of the output. vyos.vyos up to 6.2.0 does not strip it, so
`stdout[0]` of every vyos_command began with a control sequence and a
newline, and checks that compare the output exactly failed.

The two patterns below are copied from plugins/terminal/vyos.py on the
collection's `main` branch, which fixes this but is not in a release yet.
Delete this file once the collection in the dev shell carries the fix.

The inventory names the router's network OS as plain `vyos`, so Ansible
finds this file (ansible.cfg: terminal_plugins) before it follows the
built-in redirect to vyos.vyos.vyos. The cliconf plugin is still the
collection's own.
"""

from __future__ import annotations

import re

from ansible_collections.vyos.vyos.plugins.terminal.vyos import (
    TerminalModule as CollectionTerminalModule,
)


class TerminalModule(CollectionTerminalModule):
    ansi_re = [
        # bracketed paste; must come before "\x08." which can eat its ESC
        re.compile(rb"\x1b\[\?2004[hl]"),
        # 512-column wrap artefact; must come before "\x08." which eats the real character
        re.compile(rb" \x08"),
    ] + CollectionTerminalModule.ansi_re
