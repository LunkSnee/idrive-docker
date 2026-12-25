#!/usr/bin/env bash
# Offline upgrade test: config volumes of older images must work on a new image without help from
# the user. Needs only Docker, no IDrive account. See docs/idrive-3.18.md for what is tested.
#
# Usage: ./tests/upgrade-test.sh <image> [<older image>...]
# Without older images it uses every IDrive version published on GHCR before 3.18. The first one
# to be used for the special cases (interrupted move, going back, ...) is the last in the list.
# CASES="rollback machine_id" runs only those cases.
set -euo pipefail

IMAGE="${1:?usage: $0 <image> [<older image>...]}"
shift
if [ "$#" -gt 0 ]; then
    OLD_IMAGES=("$@")
else
    OLD_IMAGES=()
    for v in 3.11.0 3.12.0 3.13.0 3.14.0 3.15.0 3.16.0 3.17.0 3.17.1 3.17.2 3.17.3; do
        OLD_IMAGES+=("ghcr.io/lunksnee/idrive-docker:$v")
    done
fi
OLD="${OLD_IMAGES[-1]}"
RUN_ID="idrive-upg-$$"
V=/opt/IDriveForLinux/idriveIt
LOGDIR=$(mktemp -d)

cleanup() {
    set +e
    docker ps -aq --filter "name=^${RUN_ID}-" | xargs -r docker rm -fv >/dev/null 2>&1
    docker volume ls -q --filter "name=^${RUN_ID}-" | xargs -r docker volume rm -f >/dev/null 2>&1
    rm -rf "$LOGDIR"
}
trap cleanup EXIT

# ---- helpers; each case runs in its own subshell with NAME set (container and volume prefix) ----
fail() {
    echo "FAIL: $*"
    docker ps -aq --filter "name=^$NAME" | while read -r id; do
        echo "--- logs of $(docker inspect --format '{{.Name}} (exit {{.State.ExitCode}})' "$id")"
        docker logs "$id" 2>&1 | tail -n 25
    done
    exit 1
}

# seed <image> [<extra CONFIGURATION_FILE JSON>]: an account as IDrive before 3.18 saves it, written
# with that image's own ENCRYPT, with a job every minute that leaves a file (@FIRED@) behind.
seed() {
    docker run --rm -i -v "$NAME:$V" --entrypoint bash "$1" -s "${2:-}" <<'SEED'
set -euo pipefail
v=/opt/IDriveForLinux/idriveIt; o=/opt/IDriveForLinux/idriveIt.orig.tar.gz
[ ! -f "$o" ] || tar --skip-old-files -xzf "$o" -C /opt/IDriveForLinux
p="$v/user_profile/root/testuser"
mkdir -p "$p/.userInfo" "$p/.trace" "$p/Backup/DefaultBackupSet/LOGS" "$v/cache"
for f in IDPWD IDENPWD IDPWD_SCH; do printf dummy > "$p/.userInfo/$f"; done
printf log > "$p/Backup/DefaultBackupSet/LOGS/1795000001_Success_Scheduled"
enc() { printf '%s' "$1" > /tmp/plain; : > "$2"; /opt/IDriveForLinux/bin/idrive --utilities ENCRYPT /tmp/plain "$2" >/dev/null; [ -s "$2" ]; }
enc /source/1/ "$p/Backup/DefaultBackupSet/BackupsetFile.enc"
enc '{"root":{"isLoggedin":1,"userid":"testuser"}}' "$v/cache/idriveuser.txt"
enc "{\"USERNAME\":{\"VALUE\":\"testuser\"},\"ENCRYPTIONTYPE\":{\"VALUE\":\"DEFAULT\"},\"RMSH\":{\"VALUE\":\"x\"},\"RESTORELOCATION\":{\"VALUE\":\"$p/Restore\"},\"UPTIME\":{\"VALUE\":\"1999-01-01 00:00\"}$1}" "$p/CONFIGURATION_FILE"
job='"m":"*/1","h":"*","dom":"*","mon":"*","dow":"*"'
enc "{\"root\":{\"testuser\":{\"backup\":{\"default_backupset\":{$job,\"cmd\":\"touch $v/fired\",\"settings\":{\"status\":\"enabled\"}}},\"otherInfo\":{\"settings\":{\"status\":\"ACTIVE\"}}}}}" "$v/idrivecrontab.json"
SEED
}

in_volume() { docker run --rm -i -v "$NAME:$V" --entrypoint bash "$IMAGE" -c "cd $V; $1"; }
start() { local n=$1; shift; docker run -d --name "$NAME-$n" "$@" >/dev/null; }
running() { [ "$(docker inspect --format '{{.State.Running}}' "$NAME-$1")" = true ]; }
# Not `docker logs | grep -q`: with pipefail, that fails when grep stops reading early.
logged() { local text; text=$(docker logs "$NAME-$1" 2>&1); grep -q -- "$2" <<<"$text"; }
stop() { docker stop -t 15 "$NAME-$1" >/dev/null; }

# healthy <container>: the health check passes for a set-up, logged-in account.
healthy() {
    local out=""
    for _ in $(seq 1 60); do
        running "$1" || fail "container $1 stopped"
        logged "$1" "Polling for auth" && out=$(docker exec "$NAME-$1" idrive-init.py healthcheck 2>&1) && break
        sleep 1
    done
    [ -z "$out" ] || fail "$1 unhealthy: $out"
    logged "$1" "configured=True logged_in=True .*cron_status=ACTIVE" || fail "$1: account not recognised"
}

# account_ok <container>: everything of the seeded account is there, readable, and on the volume.
account_ok() {
    healthy "$1"
    docker exec -i "$NAME-$1" bash -s <<'CHECK' || fail "$1: account data after the upgrade"
set -euo pipefail
v=/opt/IDriveForLinux/idriveIt; r=/root/.config/idrive; p=$r/testuser
dec() { rm -f /tmp/dec; /opt/IDriveForLinux/bin/idrive --utilities DECRYPT "$1" /tmp/dec >/dev/null; cat /tmp/dec; }
[ "$(realpath $r)" = "$(realpath $v/.config/idrive)" ]
[ ! -e $v/user_profile ] && [ ! -e $v/idrivecrontab.json ] && [ ! -e $v/cache/idriveuser.txt ]
for f in IDPWD IDENPWD IDPWD_SCH; do [ "$(cat $p/.userInfo/$f)" = dummy ]; done
[ "$(cat $p/Backup/DefaultBackupSet/LOGS/1795000001_Success_Scheduled)" = log ]
[ "$(dec $p/Backup/DefaultBackupSet/BackupsetFile.enc)" = /source/1/ ]
cfg=$(dec $p/CONFIGURATION_FILE)
grep -q '"RESTORELOCATION":{"VALUE":"/root/.config/idrive/testuser/Restore"}' <<<"$cfg" || { echo "$cfg"; exit 1; }
if grep -q 1999-01-01 <<<"$cfg"; then echo "UPTIME not updated"; exit 1; fi
grep -q default_backupset <<<"$(dec $r/idrivecrontab.json)"
CHECK
}

# schedule_runs <container>: IDrive's scheduler runs the seeded job (once a minute).
schedule_runs() {
    docker exec "$NAME-$1" rm -f "$V/fired"
    for _ in $(seq 1 100); do docker exec "$NAME-$1" test -e "$V/fired" && return 0; sleep 1; done
    fail "$1: the scheduled job did not run"
}

# refuses <container> <message>: exit 4 with the message, and the older data untouched.
refuses() {
    for _ in $(seq 1 30); do running "$1" || break; sleep 1; done
    if running "$1"; then fail "$1 did not stop"; fi
    [ "$(docker inspect --format '{{.State.ExitCode}}' "$NAME-$1")" = 4 ] || fail "$1: expected exit code 4"
    logged "$1" "$2" || fail "$1: message not found: $2"
}
legacy_untouched() { in_volume "[ -s user_profile/root/testuser/CONFIGURATION_FILE ] && [ -s idrivecrontab.json ] && [ -s cache/idriveuser.txt ]" || fail "older data was changed"; }

# ---- cases ----
# The older image really runs on the volume first, then the new one, then a recreated container.
case_version() {
    seed "$1"
    start old -v "$NAME:$V" "$1"; sleep 12; stop old
    start new -v "$NAME:$V" "$IMAGE"; account_ok new; schedule_runs new
    docker exec "$NAME-new" sh -c "[ \"\$(stat -c %a $V/settings-before-3.18.tar.gz)\" = 600 ]" || fail "no settings backup"
    docker rm -f "$NAME-new" >/dev/null          # an unclean stop and a new container
    start again -v "$NAME:$V" "$IMAGE"; account_ok again; schedule_runs again
    if logged again "Moving the settings"; then fail "moved the data twice"; fi
}

# Killed at any point of the move, the next start completes it. A large file would make a copy slow.
case_interrupted() {
    seed "$OLD"
    in_volume "head -c 300000000 /dev/urandom > user_profile/root/testuser/Backup/big"
    for delay in 0.1 0.3 0.5 0.7 0.9 1.1; do
        start "k$delay" -v "$NAME:$V" "$IMAGE"; sleep "$delay"; docker rm -f "$NAME-k$delay" >/dev/null
    done
    start new -v "$NAME:$V" "$IMAGE"; account_ok new
    docker exec "$NAME-new" sh -c "[ \$(stat -c %s /root/.config/idrive/testuser/Backup/big) = 300000000 ]" || fail "large file lost"
    # The copy for going back is the first, complete one, however often the move was interrupted.
    in_volume "[ ! -e .moving-to-3.18 ] && tar -tzf settings-before-3.18.tar.gz | grep -c -e cache/idriveuser.txt -e idrivecrontab.json -e testuser/CONFIGURATION_FILE | grep -qx 3" || fail "incomplete settings backup"
}

# Stopped between any two items (a Python exception at each rename in turn).
case_interrupted_steps() {
    docker run --rm -i --entrypoint python3 "$IMAGE" - <<'PY' || fail "interrupted between two items"
import importlib.util, os, shutil, sys
spec = importlib.util.spec_from_file_location("m", "/usr/local/bin/idrive-init.py")
m = importlib.util.module_from_spec(spec); sys.modules["m"] = m; spec.loader.exec_module(m)
b = m.BASE_DIR
old = {"user_profile/root/a/CONFIGURATION_FILE": "cfg", "user_profile/root/b/x": "b", "user_profile/root/.trace/traceLog.txt": "t",
       "user_profile/root/dashboard.pid": "1", "user_profile/odd": "?", "cache/idriveuser.txt": "user", "cache/proxy.info": "proxy",
       "idrivecrontab.json": "cron", "cache/version": "3.17.3"}
new = {"a/CONFIGURATION_FILE": "stale", "idrivecrontab.json": "stale", "cache/idriveuser.txt": "stale", "cache/proxy.info": "stale"}
def files(root):
    return {os.path.relpath(os.path.join(d, f), root): open(os.path.join(d, f)).read() for d, _, fs in os.walk(root) for f in fs if not f.endswith(".gz")}
def write(root, items):
    for k, v in items.items():
        os.makedirs(os.path.dirname(os.path.join(root, k)), exist_ok=True); open(os.path.join(root, k), "w").write(v)
move = m._move
for conflict in (False, True):
    for stop in range(1, 40):
        for e in os.listdir(b):
            p = os.path.join(b, e); shutil.rmtree(p) if os.path.isdir(p) else os.unlink(p)
        write(b, old)
        if conflict: write(m.PROFILE_ROOT, new)
        n = 0
        def flaky(src, dest):
            global n
            n += 1
            if n == stop: raise KeyboardInterrupt
            move(src, dest)
        m._move = flaky
        try: m.migrate_legacy_layout(); done = True
        except KeyboardInterrupt: done = False
        m._move = move
        if not done: m.migrate_legacy_layout()
        assert os.path.exists(m.MIGRATING_MARKER); os.unlink(m.MIGRATING_MARKER)
        got = files(m.PROFILE_ROOT)
        want = {"a/CONFIGURATION_FILE": "cfg", "b/x": "b", ".trace/traceLog.txt": "t", "cache/idriveuser.txt": "user", "cache/proxy.info": "proxy", "idrivecrontab.json": "cron"}
        assert got == want, (conflict, stop, got)
        everything = list(files(b).values())
        assert "?" in everything and (not conflict or everything.count("stale") == 4), (conflict, stop, everything)
        assert not os.path.exists(m.LEGACY_PROFILES)
        if done: break
    assert done and stop > 5

# Across file systems: stopped at each rename, and halfway through deleting a copied original.
import errno
rename, rmtree = os.rename, shutil.rmtree
def across(src, dest):
    if src.startswith((m.LEGACY_PROFILES, m.CACHE_DIR, m.LEGACY_CRONTAB_FILE)) and dest.startswith(m.HOME_CONFIG_DIR):
        raise OSError(errno.EXDEV, "cross-device")
    step(); rename(src, dest)
def step():
    global n
    n += 1
    if n == stop: raise KeyboardInterrupt
def half(path, **kw):
    for d, _, fs in os.walk(path):
        for f in fs[:1]: os.unlink(os.path.join(d, f)); step()
    rmtree(path, **kw)
for stop in range(1, 80):
    for e in os.listdir(b):
        p = os.path.join(b, e); rmtree(p) if os.path.isdir(p) else os.unlink(p)
    write(b, old | {"user_profile/root/a/second": "2"})
    n = 0; os.rename, shutil.rmtree = across, half
    try: m.migrate_legacy_layout(); done = True
    except KeyboardInterrupt: done = False
    os.rename = lambda s, d: across(s, d); stop_was, stop = stop, -1
    if not done: m.migrate_legacy_layout()
    os.rename, shutil.rmtree, stop = rename, rmtree, stop_was
    got = files(m.PROFILE_ROOT)
    assert got == want | {"a/second": "2"}, (stop, got)
    if done: break
assert done and stop > 15
PY
}

# Going back: unpack the saved settings and use the older image. Upgrading again, the account of the
# older image is the current one; what it replaces is kept.
case_rollback() {
    seed "$OLD"
    start new -v "$NAME:$V" "$IMAGE"; account_ok new; stop new
    in_volume "tar -xzf settings-before-3.18.tar.gz"
    start old -v "$NAME:$V" "$OLD"; healthy old; schedule_runs old; stop old
    in_volume "mkdir -p user_profile/root/testuser/Backup/DefaultBackupSet/LOGS; printf log > user_profile/root/testuser/Backup/DefaultBackupSet/LOGS/1795000001_Success_Scheduled"
    start new2 -v "$NAME:$V" "$IMAGE"; account_ok new2; schedule_runs new2
    in_volume "ls -d replaced-*/testuser >/dev/null" || fail "the replaced data was not kept"
}

# An older image started on a 3.18 volume without going back adds only empty defaults, which must
# not replace the current account.
case_old_image_in_between() {
    seed "$OLD"
    start new -v "$NAME:$V" "$IMAGE"; account_ok new
    docker exec "$NAME-new" sh -c 'printf mine > /root/.config/idrive/cache/proxy.test; cp /root/.config/idrive/cache/idriveuser.txt /root/.config/idrive/cache/proxy.info'
    sum=$(docker exec "$NAME-new" md5sum /root/.config/idrive/cache/proxy.info | cut -d' ' -f1); stop new
    start old -v "$NAME:$V" "$OLD"; sleep 10; stop old
    start new2 -v "$NAME:$V" "$IMAGE"; account_ok new2
    [ "$(docker exec "$NAME-new2" md5sum /root/.config/idrive/cache/proxy.info | cut -d' ' -f1)" = "$sum" ] || fail "defaults replaced the proxy settings"
}

# A config folder that belongs to another user (chown on the host): IDrive 3.18 would run no jobs.
case_other_owner() {
    seed "$OLD"; in_volume "chown -R 1000:1000 ."
    start new -v "$NAME:$V" "$IMAGE"; account_ok new; stop new
    in_volume "chown -R 1000:1000 ."               # and again, on the new layout
    start new2 -v "$NAME:$V" "$IMAGE"; account_ok new2; schedule_runs new2
}

# Files that cannot belong to root (as on SMB or squashed NFS; here: no CHOWN capability).
case_cannot_own() {
    seed "$OLD"; in_volume "chown -R 1000:1000 ."
    start new --cap-drop CHOWN -v "$NAME:$V" "$IMAGE"
    refuses new "cannot be given to root"
}

case_read_only_volume() {
    seed "$OLD"
    start new -v "$NAME:$V:ro" "$IMAGE"; refuses new "is not writable"; legacy_untouched
}

# The older profile folder mounted on its own.
case_split_mounts() {
    seed "$OLD"
    docker volume create "$NAME-prof" >/dev/null
    start new -v "$NAME:$V" -v "$NAME-prof:$V/user_profile" "$IMAGE"; refuses new "separate mount"
    in_volume "[ -s idrivecrontab.json ] && [ -s cache/idriveuser.txt ]" || fail "older data was changed"
}

# No free space: moving needs none, only the backup of the settings is skipped.
case_disk_full() {
    docker volume create --driver local --opt type=tmpfs --opt device=tmpfs --opt o=size=40m "$NAME" >/dev/null
    # A tmpfs volume lives as long as a container uses it.
    start hold -v "$NAME:$V" --entrypoint sleep "$IMAGE" 300
    seed "$OLD"
    docker exec "$NAME-hold" sh -c "cat /dev/zero > $V/user_profile/root/testuser/Backup/fill 2>/dev/null; rm -f $V/idevsutil_sync; head -c 200000 /dev/zero > $V/fill2; true"
    start new -v "$NAME:$V" "$IMAGE"
    for _ in $(seq 1 20); do docker logs "$NAME-new" 2>&1 | grep -qE "Settings moved|ERROR" && break; sleep 1; done
    docker exec "$NAME-hold" sh -c "[ ! -e $V/user_profile ] && [ -s $V/.config/idrive/testuser/CONFIGURATION_FILE ] && [ -s $V/.config/idrive/idrivecrontab.json ] && [ -s $V/.config/idrive/cache/idriveuser.txt ]" ||
        fail "account data with a full disk"
}

# Mounts inside the older account folder: a tmpfs for IDrive's queue files, and a restore folder.
# They must not keep the account from being moved, on any later start either, and their contents
# are the user's.
case_inner_mounts() {
    seed "$OLD"
    local old=$V/user_profile/root/testuser cfg=$V/.config/idrive/testuser m
    docker volume create "$NAME-res" >/dev/null
    docker run --rm -v "$NAME-res:/r" --entrypoint sh "$IMAGE" -c 'echo mine > /r/file; echo mine > /r/x.lock'
    m=(-v "$NAME:$V" --tmpfs "$old/CDPDBDUMP" -v "$NAME-res:$old/Restore_Data")
    start new "${m[@]}" "$IMAGE"; account_ok new
    logged new "change its path to $cfg/CDPDBDUMP" || fail "no hint about the mount"
    docker restart -t 15 "$NAME-new" >/dev/null; sleep 3; account_ok new
    docker rm -f "$NAME-new" >/dev/null
    start again "${m[@]}" "$IMAGE"; account_ok again; schedule_runs again
    docker rm -f "$NAME-again" >/dev/null
    start fixed -v "$NAME:$V" --tmpfs "$cfg/CDPDBDUMP" -v "$NAME-res:$cfg/Restore_Data" "$IMAGE"; account_ok fixed
    docker exec "$NAME-fixed" sh -c "[ \"\$(cat $cfg/Restore_Data/file $cfg/Restore_Data/x.lock | grep -c mine)\" = 2 ] && [ \"\$(stat -c %a $V/.config)\" = 700 ]" || fail "mounted files changed"
    in_volume '! ls -d replaced-* 2>/dev/null' || fail "set empty folders aside"
}

# The same mount already changed to the new path before the first start of the new image.
case_inner_mount_new_path() {
    seed "$OLD"
    start new -v "$NAME:$V" --tmpfs "$V/.config/idrive/testuser/CDPDBDUMP" "$IMAGE"; account_ok new
    docker rm -f "$NAME-new" >/dev/null
    start again -v "$NAME:$V" --tmpfs "$V/.config/idrive/testuser/CDPDBDUMP" "$IMAGE"; account_ok again; schedule_runs again
    docker exec "$NAME-again" mountpoint -q "$V/.config/idrive/testuser/CDPDBDUMP" || fail "mount not in place"
}

# An older image that was never set up: like a fresh start, with nothing to move or keep.
case_never_set_up() {
    start old -v "$NAME:$V" "$OLD"; sleep 8; stop old
    start new -v "$NAME:$V" "$IMAGE"
    for _ in $(seq 1 30); do logged new "Polling for auth" && break; sleep 1; done
    logged new "configured=False logged_in=False" || fail "not started"
    docker exec "$NAME-new" sh -c "idrive-init.py healthcheck && [ ! -e $V/user_profile ] && [ ! -e $V/settings-before-3.18.tar.gz ]" || fail "not like a fresh start"
}

# A damaged login file: the container runs and reports it, and everything else is kept.
case_damaged_login() {
    seed "$OLD"; in_volume "printf garbage > cache/idriveuser.txt"
    start new -v "$NAME:$V" "$IMAGE"
    for _ in $(seq 1 30); do logged new "Polling for auth" && break; sleep 1; done
    docker exec "$NAME-new" sh -c "! idrive-init.py healthcheck 2>/dev/null && [ -s $V/.config/idrive/testuser/CONFIGURATION_FILE ] && [ -s $V/.config/idrive/idrivecrontab.json ]" || fail "damaged login"
}

# IDrive's folder on a volume of its own, inside the config volume: a move between file systems.
case_nested_mount() {
    seed "$OLD"
    docker volume create "$NAME-cfg" >/dev/null
    start new -v "$NAME:$V" -v "$NAME-cfg:$V/.config/idrive" "$IMAGE"; account_ok new
    docker rm -f "$NAME-new" >/dev/null
    start new2 -v "$NAME:$V" -v "$NAME-cfg:$V/.config/idrive" "$IMAGE"; account_ok new2
}

# The same, killed while copying or deleting: never lose the data or prefer a partial copy.
case_nested_interrupted() {
    seed "$OLD"
    in_volume "mkdir user_profile/root/testuser/Backup/many; cd user_profile/root/testuser/Backup/many; seq 1 20000 | xargs touch; head -c 200000000 /dev/zero > big"
    docker volume create "$NAME-cfg" >/dev/null
    local d; for d in 0.6 0.8 1.0 1.2 1.5 1.8 2.1 2.5; do
        start "k$d" -v "$NAME:$V" -v "$NAME-cfg:$V/.config/idrive" "$IMAGE"; sleep "$d"; docker rm -f "$NAME-k$d" >/dev/null
    done
    start new -v "$NAME:$V" -v "$NAME-cfg:$V/.config/idrive" "$IMAGE"; account_ok new
    docker exec "$NAME-new" sh -c "cd /root/.config/idrive/testuser/Backup/many && [ \$(ls | wc -l) = 20001 ] && [ \$(stat -c %s big) = 200000000 ] && [ ! -e $V/.copied-to-3.18 ]" || fail "files lost"
}

# The same volume given by its path through the image's link: Docker may mount it before the config
# volume, which then hides it. The account is there or the container refuses; it never seems gone.
case_nested_mount_by_link() {
    seed "$OLD"
    docker volume create "$NAME-cfg" >/dev/null
    local i order n=0
    start setup -v "$NAME:$V" -v "$NAME-cfg:$V/.config/idrive" "$IMAGE"; account_ok setup
    docker rm -f "$NAME-setup" >/dev/null
    for i in 1 2 3 4 5 6; do
        order=(-v "$NAME:$V" -v "$NAME-cfg:/root/.config/idrive")
        [ $((i % 2)) = 0 ] || order=(-v "$NAME-cfg:/root/.config/idrive" -v "$NAME:$V")
        start "l$i" "${order[@]}" "$IMAGE"
        for _ in $(seq 1 60); do running "l$i" || break; ! logged "l$i" "Polling for auth" || break; sleep 1; done
        if running "l$i"; then account_ok "l$i"; else refuses "l$i" "is hidden by the config volume"; n=$((n + 1)); fi
        docker rm -f "$NAME-l$i" >/dev/null
    done
    echo "hidden in $n of 6 starts"
    start last -v "$NAME:$V" -v "$NAME-cfg:$V/.config/idrive" "$IMAGE"; account_ok last
}

# Something mounted over /root that hides the image's link: root gets another home folder. (An
# empty named volume is no problem: Docker copies the link into it.)
case_root_mounted() {
    seed "$OLD"
    start new -v "$NAME:$V" --tmpfs /root "$IMAGE"; healthy new
    logged new "is not on the config volume" || fail "the other home folder is not used; test is moot"
    docker exec "$NAME-new" sh -c "[ ! -e /root/.config ] && [ -s $V/.config/idrive/testuser/CONFIGURATION_FILE ] && [ -d $V/.config/idrive/.trace ]" || fail "data outside the volume"
    schedule_runs new
    docker rm -f "$NAME-new" >/dev/null
    start new2 -v "$NAME:$V" "$IMAGE"; healthy new2  # and without the mount again
}

case_read_only_root() {
    seed "$OLD"
    start new --read-only --tmpfs /tmp --tmpfs /run -v "$NAME:$V" "$IMAGE"; account_ok new; schedule_runs new
}

# With a machine ID IDrive encrypts its settings. They must survive a container without it, and
# another ID must be reported instead of losing the account.
case_machine_id() {
    seed "$OLD"
    docker volume create "$NAME-id" >/dev/null
    in_id() { docker run --rm -v "$NAME-id:/id" --entrypoint sh "$IMAGE" -c "$1"; }
    in_id 'echo 0123456789abcdef0123456789abcdef > /id/a; echo ffffffffffffffffffffffffffffffff > /id/b'
    # As with `-v /etc/machine-id:/etc/machine-id:ro`; the entry point is not changed otherwise.
    for id in a b; do
        docker create --name "$NAME-$id" -v "$NAME:$V" "$IMAGE" >/dev/null
        in_id "cat /id/$id" | docker run --rm -i --entrypoint sh "$IMAGE" -c 'cat > /tmp/machine-id; tar -C /tmp -c machine-id' | docker cp - "$NAME-$id:/etc/"
    done
    docker start "$NAME-a" >/dev/null; account_ok a
    docker exec "$NAME-a" sh -c 'head -c 5 /root/.config/idrive/testuser/CONFIGURATION_FILE' | grep -q IDE2: || fail "settings were not encrypted; test is moot"
    docker rm -f "$NAME-a" >/dev/null
    start none -v "$NAME:$V" "$IMAGE"; account_ok none; schedule_runs none
    docker rm -f "$NAME-none" >/dev/null
    docker start "$NAME-b" >/dev/null; account_ok b                 # not a mount: put back
    docker rm -f "$NAME-b" >/dev/null
    start mounted -v "$NAME:$V" --mount "type=volume,src=$NAME-id,dst=/etc/machine-id,volume-subpath=b,readonly" "$IMAGE"
    refuses mounted "encrypted with another machine ID"
    docker rm -f "$NAME-mounted" >/dev/null
    start last -v "$NAME:$V" "$IMAGE"; account_ok last
}

# ---- run the cases side by side, two per CPU (at most JOBS) ----
JOBS="${JOBS:-$(( $(nproc) * 2 ))}"
names=()
run() {
    local name=$1; shift
    [ -z "${CASES:-}" ] || [[ " $CASES " == *" $name "* ]] || return 0
    names+=("$name")
    while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do sleep 0.5; done
    ( NAME="$RUN_ID-$name"; docker volume inspect "$NAME" >/dev/null 2>&1 || [ "$name" = disk_full ] || docker volume create "$NAME" >/dev/null
      "$@" || exit 1
      docker ps -aq --filter "name=^$NAME-" | xargs -r docker rm -fv >/dev/null ) > "$LOGDIR/$name.log" 2>&1 && : > "$LOGDIR/$name.ok" &
}
for img in "${OLD_IMAGES[@]}"; do docker image inspect "$img" >/dev/null 2>&1 || docker pull -q "$img" >/dev/null & done; wait
echo "=== Upgrading to $IMAGE ==="
for img in "${OLD_IMAGES[@]}"; do run "from_${img##*:}" case_version "$img"; done
for c in interrupted interrupted_steps rollback old_image_in_between other_owner cannot_own read_only_volume split_mounts inner_mounts inner_mount_new_path nested_interrupted \
         never_set_up damaged_login disk_full nested_mount nested_mount_by_link root_mounted read_only_root machine_id; do
    run "$c" "case_$c"
done
wait
failed=0
for n in "${names[@]}"; do
    if [ -e "$LOGDIR/$n.ok" ]; then echo "ok    $n$(sed -n "s/^hidden in/: &/p" "$LOGDIR/$n.log")"; else echo "FAIL  $n"; sed 's/^/      /' "$LOGDIR/$n.log"; failed=1; fi
done
[ "$failed" = 0 ] || exit 1
echo "PASS: upgrade test for $IMAGE"
