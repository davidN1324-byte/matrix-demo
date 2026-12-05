# Project update

[← Contents](../../README.md)

Chain: `<NEW>` (new copy) —`sync.sh --to <PROJECT>`-> `<PROJECT>` —`sync.sh`-> `$DATA_ROOT/stack`.
Your own edits are not overwritten (conflict -> a `.new` file), only new keys are added to `.env`, migrations run,
and "What's new" from [changelog.md](../changelog.md) is shown. Run `--dry-run` first.

```bash
bash <NEW>/stack/scripts/sync.sh --to <PROJECT> --dry-run
bash <NEW>/stack/scripts/sync.sh --to <PROJECT>
DATA_ROOT=… bash <PROJECT>/stack/scripts/sync.sh --dry-run      # [Home], root
DATA_ROOT=… bash <PROJECT>/stack/scripts/sync.sh
```
Windows: `start.ps1` offers `sync.sh` itself when `<PROJECT>` has a newer version. Linux: the `matrix-stack` service
(`/etc/matrix-stack.conf`, `PROJECT_SYNC=auto|check|off`).
If "What to do" mentions VPS files, run `matrix-vps-install.sh` again ([vps.md](../public/vps.md)).

How it detects your edits: `sync.sh` keeps a pristine copy of the previous version (`.upstream/`). A file equal to that
copy is yours-unchanged and gets updated; a file that differs is yours-edited and the new version lands next to it as `.new`.

Rules for development: a new variable -> `.env.example` with a safe value; a computed value -> a migration
`stack/migrations/NNNN-*.sh` ([README](../../stack/migrations/README.txt)); always an entry in `docs/changelog.md` and a
new date in `stack/VERSION`.
