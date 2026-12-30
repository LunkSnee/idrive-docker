# Changelog

Changes that matter to people running the image. Every build is listed under [Releases](https://github.com/LunkSnee/idrive-docker/releases).

## New setting: `IDRIVE_FILE_WATCHER`

`IDRIVE_FILE_WATCHER=false` turns off IDrive's file watcher, which can use a lot of CPU between backups. IDrive runs it whenever the backup set is not empty, even with Continuous Data Protection (CDP) disabled. With it off, CDP backups do not run and each scheduled backup rescans the backup set. The default is `true`: nothing changes unless you set it.

## IDrive 3.18.0

**Most people have nothing to change.** With one volume or folder mounted at `/opt/IDriveForLinux/idriveIt`, pull the image and recreate the container as usual. Login, settings, backup sets, schedule and logs carry over from every earlier image (IDrive 3.11.0 to 3.17.3).

**On arm64, do not use `3.18.0-r1`, `3.17.3-r1` or `3.17.3-r2`:** scheduled backups are canceled at once with `Failed to connect. Try again.` in the log, while the container stays healthy. Backups started by hand work. `3.18.0-r2` and `3.17.3-r3` fix this. Older versions on arm64 were not tested and probably have the same fault. amd64 is not affected.

`3.18.0-r1` and `3.18.0-r2` were published on 2026-12-25. `latest` has been on 3.18.0 since 2026-12-26.

### Check before upgrading

| If you... | Then |
|---|---|
| keep the config folder on an SMB share, or on NFS with `root_squash` | **Move it to a named volume or local folder first,** or stay on `3.17.3`. IDrive 3.18 ignores a login and schedule that `root` does not own. The container stops with exit code 4 and changes nothing. |
| mount `user_profile`, `user_profile/root` or the account folder separately | **Put the contents in the folder mounted at `/opt/IDriveForLinux/idriveIt` first,** and mount only that. The container stops with exit code 4 until then. |
| mount something deeper inside the account folder (a tmpfs, a restore folder) | Change `user_profile/root/<account>/...` to `.config/idrive/<account>/...`. The container works either way, but the old mount has no effect and logs a warning. |
| read IDrive's files with your own scripts or monitoring | Use the new paths below. |
| mount a second volume at `/root/.config/idrive` | Remove that mount. It is not needed, and the container stops with exit code 4 when it is hidden by the config volume. |
| run `/etc/idrivecron` or read `/etc/idrivecrontab.json` in the container | Both are gone. Use `idrive`, and `.config/idrive/idrivecrontab.json` on the volume. |

With `restart: unless-stopped`, a container that stops with exit code 4 shows as `Restarting (4)` in `docker ps`. `docker logs idrive` says what to change. No backups run until then.

### Moved files

IDrive 3.18 keeps its data in a new place. The container moves it on the config volume at the first start:

| Before | Now |
|---|---|
| `user_profile/root/<account>/` | `.config/idrive/<account>/` |
| `cache/idriveuser.txt` (login) | `.config/idrive/cache/idriveuser.txt` |
| `idrivecrontab.json` (schedule) | `.config/idrive/idrivecrontab.json` |

### Folders and files you may see

| On the config volume | What to do |
|---|---|
| `.config/` | **Keep.** Your login, settings, schedule and logs. |
| `cache/`, `idevsutil*` | Keep. Still used. |
| `user_profile/`, `idrivecrontab.json` | Gone after the upgrade. Do not create them again. |
| `settings-before-3.18.tar.gz` | Needed only to go back to 3.17.3. Delete it once backups have run well for a while. It contains your saved login, so keep it private. |
| `replaced-<date>/` | Appears only if you went back to an older image and upgraded again, or had unexpected files there. Delete it when you miss nothing. |
| `.unused-mounts/` | Appears only with an outdated mount inside `user_profile`. Correct the mount, then delete the folder. |

### Going back to 3.17.3

Changing the tag alone is not enough: unpack `settings-before-3.18.tar.gz` first. See [the commands](docs/idrive-3.18.md#for-users-upgrading-and-going-back).

### Also changed

- The container stops with exit code 4, and says why, when starting IDrive could lose your settings.
- Files in the config folder that belong to another user are given to `root` at each start.
- A connection error during automated login is retried at once, then with growing pauses. Before, it paused automated login until you reset it. IDrive 3.18.0 often gets one: `Unable to connect to the server(404)`. If you log in by hand and see it, just try again.
- From `3.18.0-r3`, the arm64 image has no 32-bit ARM libraries. All of IDrive's arm64 programs are 64-bit.
- The image has no `/etc/machine-id`, because IDrive 3.18 would encrypt its settings for that one container.

Details and a step-by-step comparison with 3.17.3: [docs/idrive-3.18.md](docs/idrive-3.18.md).
