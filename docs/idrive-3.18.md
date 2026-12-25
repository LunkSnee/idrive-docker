# IDrive 3.18.0 in this image: what changed and how upgrades work

IDrive for Linux 3.18.0 moved all account data out of its program folder. An image made for 3.17 does not even build with it, and with only the build fixed, the login, settings and schedule would end up inside the container and be lost when it is recreated. This page describes what 3.18.0 does at each step compared with 3.17.3, and what the image does about it.

It was written from tests with the published images and a live account, and from comparing the two clients. Statements marked *(from the client's code)* were not seen happening in a test.

- [For users: upgrading and going back](#for-users-upgrading-and-going-back)
- [Where the files are](#where-the-files-are)
- [Step by step: 3.17.3 and 3.18.0](#step-by-step-3173-and-3180)
- [Why the image moves the data itself](#why-the-image-moves-the-data-itself)
- [What the image does at each start](#what-the-image-does-at-each-start)
- [When the container refuses to start (exit code 4)](#when-the-container-refuses-to-start-exit-code-4)
- [What is tested](#what-is-tested)

## For users: upgrading and going back

**Upgrading** from any image of this repository (IDrive 3.11.0 to 3.17.3): pull the new image and recreate the container. The mount stays `/opt/IDriveForLinux/idriveIt`. The login, settings, backup sets, excludes, schedule, saved private key and job logs carry over. The first start logs:

```text
[init] Moving the settings of an older IDrive version to the layout of IDrive 3.18...
[init] Saved the settings of the older IDrive version in /opt/IDriveForLinux/idriveIt/settings-before-3.18.tar.gz.
[init] Settings moved; schedule: ACTIVE.
```

**Going back** to 3.17.3 needs one extra step, because 3.17.3 does not know the new folder. With the container stopped, unpack the saved settings on the config volume, then start the older image:

```bash
docker compose stop
docker compose run --rm --no-deps --entrypoint tar idrive \
  -xzf /opt/IDriveForLinux/idriveIt/settings-before-3.18.tar.gz -C /opt/IDriveForLinux/idriveIt
# set the image to ghcr.io/lunksnee/idrive-docker:3.17.3 in compose.yaml, then:
docker compose up -d
```

Without Compose:

```bash
docker stop idrive
docker run --rm --volumes-from idrive --entrypoint tar ghcr.io/lunksnee/idrive-docker:3.18.0 \
  -xzf /opt/IDriveForLinux/idriveIt/settings-before-3.18.tar.gz -C /opt/IDriveForLinux/idriveIt
docker rm idrive
# then your usual `docker run` command, with ghcr.io/lunksnee/idrive-docker:3.17.3
```

This restores the settings as they were at the upgrade. Job logs and IDrive's local file database are not in the archive; IDrive builds the database again. Without this step an older image starts as if it had never been set up. Nothing is lost, and starting the newer image again continues where it was. (With automated login configured, the older image would instead set the account up anew, without your schedule.) Going back to versions before 3.17.3 is not recommended: in a live test 3.11.0 started with the restored settings but made no new backup.

**Upgrading again** after going back makes the older image's account the current one. The 3.18 data it replaces, with the job logs of that time, is kept in a `replaced-<date>` folder.

When everything works, `settings-before-3.18*.tar.gz` and any `replaced-<date>` folder can be deleted. The archive holds IDrive's saved login, so keep it as private as the config volume.

**Extra mounts inside the old folder.** If your compose file mounts something below `user_profile/root/<account>/`, such as a tmpfs or a restore folder, change the path to `.config/idrive/<account>/`. Until then the container works, but that mount has no effect and the log says so at each start.

## Where the files are

Paths are inside the config volume, `/opt/IDriveForLinux/idriveIt`.

| Content | Up to 3.17.3 | 3.18.0 |
|---|---|---|
| Account settings, backup sets, logs | `user_profile/root/<account>/` | `.config/idrive/<account>/` |
| Current login | `cache/idriveuser.txt` | `.config/idrive/cache/idriveuser.txt` |
| Schedule | `idrivecrontab.json` | `.config/idrive/idrivecrontab.json` |
| Proxy, bandwidth, language, theme | `cache/` | `.config/idrive/cache/` |
| Base log | `user_profile/root/.trace/traceLog.txt` | `.config/idrive/.trace/traceLog.txt` |
| Installed version | `cache/version` | `cache/version` (unchanged) |
| Transfer programs (`idevsutil*`) | volume root | volume root (unchanged) |
| Automated login history (this image) | `cache/autologin-state.json` | `cache/autologin-state.json` (unchanged) |

IDrive itself uses `~/.config/idrive`. In the image, `/root/.config` is a link to `.config` on the config volume.

## Step by step: 3.17.3 and 3.18.0

| Step | 3.17.3 | 3.18.0 | In this image |
|---|---|---|---|
| **Install** | Creates `idriveIt/cache/` and `idriveIt/user_profile/root/.trace/`, and unpacks the programs. | Creates neither. Creates `/root/.config/idrive/cache/` and `.trace/` instead. `idriveIt` holds only the `idevsutil*` programs and `inst.track`. | The build no longer touches the old `.trace` file, which is what made it fail. The installer's `/root/.config` is removed and replaced by the link. The `cache` and `.trace` folders are not recreated: IDrive creates `.trace` when it first writes a log. |
| **Home folder** | Not used. | Read from `/etc/passwd`, not from `$HOME`. | If something is mounted over `/root` and hides the link, root gets another home folder with the same link. |
| **Service start** | `/etc/idrivecron`, a link to the client, reads `/etc/idrivecrontab.json`. | Deletes the `/etc/idrivecron` link. | Starts `/opt/IDriveForLinux/bin/idrive --cron` directly and has neither link. |
| **Older data found** | – | If `idriveIt/user_profile` exists, runs `idrive --utilities MIGRATETOHOME`: copies the data to `~/.config/idrive`, deletes the original and corrects saved paths. | The image has already moved the data, so IDrive finds none. See [below](#why-the-image-moves-the-data-itself). |
| **Schedule** | One file for all users. Its owner does not matter. | One file per user. A file that the user does not own is skipped without any message; so is a link. Only jobs of the account that is logged in run. | Gives root the files at each start, and refuses to start where that is impossible. |
| **Saving settings** | Files are scrambled in IDrive's own format. | With a machine ID (`/etc/machine-id` or `/var/lib/dbus/machine-id`), files are encrypted with a key tied to it, and unreadable under any other ID. Without one, the format of 3.17.3 is used and the log says `No usable machine id, file data is not AES encrypted`. | Has no machine ID, so a volume works in every new container and on another host. If you mount one, it is remembered on the volume and put back when missing. |
| **First login, re-login** | Password, then a 2FA code. | The same prompts. Sometimes fails with `Unable to connect to the server(404)`: 3 of 9 logins in a test, against 0 of 9 with 3.17.3; trying again worked each time. Can also ask to approve the device through a link *(from the client's code)*. | Automated login retries that error at once, up to twice. An expired or repeated approval request waits 6 hours before the next try; a declined one pauses automated login. |
| **Cloud Drive session** | Saved in `/root/.config/cloud-drive`, inside the container. | The same folder. | Now on the config volume, through the link. |
| **Backup** | Uses the paths above. | The same, with the new paths. Leaves out its own folders (`/root/.config/idrive`, `/root/.config/cloud-drive`), listed in `excludedroots.txt`. | – |
| **Background services** | Dashboard, file watcher, continuous backup. | The same programs and commands. | – |
| **Logout** | Marks the account as logged out. | The same, in the new file. | Health check and watchdog read the new file. |
| **Self-update** | Scheduled job runs a saved command. | Builds the command again when the job runs *(from the client's code)*. | Stays turned off; updates come as new images. |

## Why the image moves the data itself

IDrive's own migration was tried in the image and is not safe here:

- **The schedule was lost without a message.** It only moves `/etc/idrivecrontab.json` when that is a real file. In every older image it is a link to the volume. The command still reports success.
- **An interruption lost data.** It copies, then deletes the original. Stopped during the copy and started again, it saw the partial copy, took it as complete and deleted the original.
- **Existing data won over older data.** If the new folder already existed, as after going back to an older image, the older folder was deleted unread.
- **It copied to `/root/.config/idrive`**, which without the link is inside the container.

The image instead renames each item on the same volume. This takes no extra space and no noticeable time however large the logs are, and an interrupted move continues at the next start. Nothing with content is deleted: whatever is in the way goes to a `replaced-<date>` folder. If the new folder is on a different file system, items are copied completely before the original is removed. Afterwards IDrive's command runs once, with nothing left to move, to correct the paths saved in its settings.

## What the image does at each start

`idrive-init.py prepare`, before IDrive starts:

1. Checks that the config volume is writable and can hold files owned by root.
2. Checks that root's `~/.config` leads to the config volume.
3. Moves the data of an older version, after saving its settings in `settings-before-3.18.tar.gz` (logs, databases and files over 4 MB are left out). If the disk is full, it warns and moves without the copy.
4. Gives root the files in `.config/idrive` that belong to someone else.
5. Saves or restores the machine ID, if there is one.
6. Continues as before: missing files, `idevsutil*` programs, version, boot time, self-update off, stale locks.

## When the container refuses to start (exit code 4)

Starting IDrive in these cases could lose the settings or silently run no backups. The log names the cause. With a restart policy such as `unless-stopped`, Docker keeps trying and `docker ps` shows `Restarting (4)`.

| Message | What to do |
|---|---|
| `... cannot be given to root` or `belong to user ... whatever the container does` | The config folder is on storage that does not keep root as owner, such as an SMB share or NFS with `root_squash`. Use a named volume or a local folder and copy the contents there. To keep the folder where it is, stay on 3.17.3. |
| `... is hidden by the config volume` | A second volume is mounted at `/root/.config/idrive`. It is not needed. To keep it, mount it at `/opt/IDriveForLinux/idriveIt/.config/idrive` instead. |
| `... is not writable` | Mount the config volume without `:ro`. Backup sources stay read-only. |
| `... is a separate mount` or `is a link` | `user_profile`, the account folder or its settings were mounted on their own. Put its contents in the folder mounted at `/opt/IDriveForLinux/idriveIt` and mount only that. |
| `... encrypted with another machine ID` | Remove the mount of `/etc/machine-id`; the image then uses the right ID from the volume. |
| `... encrypted with the machine ID of another container or host` | The settings were written by IDrive outside this image. Mount that machine's `/etc/machine-id`, or start with an empty volume and log in. |
| `... not on the config volume` | Something is mounted at `/root` or `/root/.config` and the image could not work around it. Remove that mount. |

## What is tested

| Test | When | What |
|---|---|---|
| `tests/smoke-test.sh` | Every build, amd64 and arm64 | Fresh start and all container behaviour, on the 3.18 layout. |
| `tests/upgrade-test.sh` | Every build, amd64 and arm64, from all ten older versions | Upgrade with a scheduled job that really runs, before and after recreating the container. Interrupted moves, also between file systems, going back and upgrading again, wrong owner, read-only or full volume, separate mounts and mounts inside the old folder, `/root` mounted, read-only root file system, machine ID added, removed and changed, damaged login file. |
| `tests/e2e-upgrade-test.sh` | By hand, with a test account | Setup with 2FA, backups, and an upgrade that keeps the login. |
