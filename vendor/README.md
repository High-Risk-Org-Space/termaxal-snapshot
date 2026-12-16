# Vendored Dependencies & Provenance

This directory contains self-contained upstream snapshots actively used as path dependencies by Termaxal.
Each directory retains its original `LICENSE` file and copyright notices.

| Directory | Version | License | Role in Termaxal |
| :--- | :--- | :--- | :--- |
| `russh/` (`russh`, `russh-config`, `cryptovec`, `russh-util`, `pageant`) | `0.65.1` (`russh`), `0.58.0` (`russh-config`) | Apache-2.0 | Core SSH2 protocol, key handling, agent client, and `~/.ssh/config` parser (`termaxal-core`). Built with the `ring` crypto backend. |
| `ratatui/` (`ratatui`, `ratatui-core`, `ratatui-widgets`, `ratatui-crossterm`, `ratatui-macros`) | `0.30.2` | MIT | Terminal dashboard UI (`termaxal-cli`). |

## Licensing Compliance & Provenance

1. All code compiled into Termaxal targets is strictly **MIT OR Apache-2.0**.
2. Upstream `LICENSE*`, `NOTICE`, and copyright headers are preserved in each subdirectory.
3. No copyleft (GPL, AGPL, or LGPL) dependencies are vendored, linked, or compiled into any target.

### Local Patches

- *None (unmodified upstream snapshots).*
