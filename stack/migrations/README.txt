Migrations: one-time changes for an already installed project that cannot be done by simply
copying files (renaming a .env variable, a new folder on the disk, a new secret, etc.).

- scripts/sync.sh runs them in name order (0001-…, 0002-…), each one once.
  Completed ones are recorded in stack/.migrations on the disk.
- A new installation (init.sh) marks all existing migrations as done.
- A migration is a bash script: it sources ../scripts/lib.sh, calls load_env, and must be idempotent
  (running it again breaks nothing). An error (exit code != 0) stops sync.sh; the migration is retried next time.
- Migrations do not add new .env variables: sync.sh does that from .env.example.
  A migration is needed only when a value must be computed (a password) or moved (a rename).

Example (0001-example.sh):

    #!/bin/bash
    # New secret FOO_SECRET for existing installations
    set -euo pipefail
    source "$(dirname "$0")/../scripts/lib.sh"
    load_env
    [ -n "${FOO_SECRET:-}" ] && [ "$FOO_SECRET" != CHANGE_ME ] && exit 0
    set_env FOO_SECRET "$(openssl rand -hex 32)"
