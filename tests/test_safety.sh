#!/usr/bin/env bash
# shellcheck disable=SC2034 # the variables are read by the code under test
# What must never happen to data: docker-backup.sh, docker-restore.sh and uninstall.sh run end to end with
# stand-ins for docker and aws that keep their state in folders — containers, volumes and a "bucket" here, so
# the checks look at what is left afterwards. jq is the real one.
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

F="$W/fake"
mkdir -p "$W/bin"
export DBT_FAKE="$F"

cat > "$W/bin/docker" <<'EOF'
#!/usr/bin/env bash
# F/c/<id>/{name,project,dir,state,image}   F/v/<volume>/…   F/log — every call
F="$DBT_FAKE"
printf 'docker %s\n' "$*" >> "$F/log"
get() { cat "$F/c/$1/$2" 2>/dev/null; }
case "$1" in
    --version) echo "Docker version 0 (stand-in)" ;;
    ps)
        shift; all=false; proj=""; id=""; fmt=""; states=" "
        while (( $# )); do
            case "$1" in
                -a|-aq) all=true ;;
                -q) ;;
                --format) fmt="$2"; shift ;;
                --filter)
                    case "$2" in
                        label=com.docker.compose.project=*) proj="${2##*=}" ;;
                        status=*) states+="${2#status=} " ;;
                        id=*) id="${2#id=}" ;;
                        volume=*) id="-none-" ;;
                    esac
                    shift ;;
            esac
            shift
        done
        for d in "$F"/c/*; do
            [[ -d "$d" ]] || continue
            c="${d##*/}"; s="$(get "$c" state)"
            [[ -n "$proj" && "$(get "$c" project)" != "$proj" ]] && continue
            [[ -n "$id" && "$c" != "$id" ]] && continue
            if [[ "$states" != " " ]]; then [[ "$states" == *" $s "* ]] || continue
            elif ! $all; then [[ "$s" == exited ]] && continue; fi
            case "$fmt" in
                *working_dir*) printf '%s\t%s\n' "$(get "$c" project)" "$(get "$c" dir)" ;;
                "") echo "$c" ;;
                *) printf '%s\t%s\n' "$c" "$(get "$c" name)" ;;
            esac
        done ;;
    inspect)
        if [[ "$2" != --format ]]; then
            cat "$F/c/$2/inspect.json" 2>/dev/null || echo '[{"Mounts":[]}]'
            exit 0
        fi
        fmt="$3"; c="$4"
        case "$fmt" in
            *'compose.project" }}|'*) echo "$(get "$c" project)|" ;;
            *docker-backup-s3.skip*) echo "" ;;
            *'"volume"'*) get "$c" volumes ;;
            *'"bind"'*) get "$c" binds ;;
            *'.Name}}'*) echo "/$(get "$c" name)" ;;
            *Config.Image*) get "$c" image ;;
            *State.Status*) get "$c" state ;;
            *) echo "" ;;
        esac ;;
    stop|start|pause|unpause)
        verb="$1"; shift
        [[ "$verb" == stop && -f "$F/slowstop" ]] && sleep 3
        for c in "$@"; do
            case "$verb" in
                stop) echo exited > "$F/c/$c/state" ;;
                start|unpause) echo running > "$F/c/$c/state" ;;
                pause) echo paused > "$F/c/$c/state" ;;
            esac
        done ;;
    exec)
        [[ -f "$F/dumpfail" ]] && { echo "pg_dumpall: error: connection to server failed" >&2; exit 1; }
        echo "-- PostgreSQL database cluster dump" ;;
    volume)
        case "$2" in
            ls) ls "$F/v" ;;
            create) mkdir -p "$F/v/${!#}" ;;
            rm) rm -rf "$F/v/${!#}" ;;
        esac ;;
    run)
        # The helper container: its mounts become the folders and files themselves
        shift; maps=(); envs=()
        while (( $# )); do
            case "$1" in
                -v) maps+=("$2"); shift ;;
                -e) envs+=("$2"); shift ;;
                alpine*) shift; break ;;
            esac
            shift
        done
        script="${!#}"
        for m in "${maps[@]}"; do
            src="${m%%:*}"; rest="${m#*:}"; dst="${rest%%:*}"
            [[ "$src" == /* ]] || { mkdir -p "$F/v/$src"; src="$F/v/$src"; }
            script="${script//"$dst"/"$src"}"
            for i in "${!envs[@]}"; do envs[i]="${envs[i]//"=$dst/"/"=$src/"}"; done
        done
        env ${envs[@]+"${envs[@]}"} sh -c "$script" ;;
    compose)
        shift; name=""; verb=""
        while (( $# )); do
            case "$1" in
                -p) name="$2"; shift ;;
                -f) shift ;;
                version|config|up) verb="$1"; break ;;
            esac
            shift
        done
        case "$verb" in
            version) echo "Docker Compose version v2" ;;
            up) echo "UP in $PWD as ${name:-(from the folder)}" >> "$F/log" ;;
            config)
                # .compose-name — a pinned name:; .compose-volumes — lines "key [explicit name]"
                if [[ -z "$name" ]]; then name="$(cat .compose-name 2>/dev/null || basename "$PWD")"; fi
                vols=""
                while read -r key explicit; do
                    [[ -n "$key" ]] && vols+="${vols:+,}\"$key\":{\"name\":\"${explicit:-${name}_$key}\"}"
                done < <(cat .compose-volumes 2>/dev/null)
                printf '{"name":"%s","volumes":{%s}}\n' "$name" "$vols" ;;
        esac ;;
esac
exit 0
EOF

cat > "$W/bin/aws" <<'EOF'
#!/usr/bin/env bash
# The S3 stand-in: objects are files in F/s3/<bucket>/<key>
F="$DBT_FAKE"
printf 'aws %s\n' "$*" >> "$F/log"
args=()
while (( $# )); do
    case "$1" in --endpoint-url|--ca-bundle) shift 2 ;; --no-progress|--only-show-errors) shift ;; *) args+=("$1"); shift ;; esac
done
set -- "${args[@]}"
opt() { local n="$1"; shift; while (( $# )); do [[ "$1" == "$n" ]] && { echo "$2"; return; }; shift; done; }
path() { case "$1" in s3://*) printf '%s/s3/%s' "$F" "${1#s3://}" ;; *) printf '%s' "$1" ;; esac; }
case "$1 $2" in
    "s3 cp")
        src="$(path "$3")"; dst="$(path "$4")"
        [[ -f "$src" ]] || exit 1
        mkdir -p "$(dirname "$dst")"; cp "$src" "$dst" ;;
    "s3 rm") rm -rf "$(path "$3")" ;;
    "s3api head-object") f="$F/s3/$(opt --bucket "$@")/$(opt --key "$@")"; [[ -f "$f" ]] || exit 1; stat -c %s "$f" ;;
    "s3api list-objects-v2")
        b="$(opt --bucket "$@")"; p="$(opt --prefix "$@")"; d="$(opt --delimiter "$@")"; q="$(opt --query "$@")"
        cd "$F/s3/$b" 2>/dev/null || { echo None; exit 0; }
        keys="$(find . -type f | sed 's|^\./||' | grep "^$p" | sort)"
        if [[ -n "$d" ]]; then sed "s|^\($p[^/]*/\).*|\1|" <<< "$keys" | sort -u | tr '\n' '\t'
        elif [[ "$q" == *LastModified* ]]; then while read -r k; do [[ -n "$k" ]] && printf '%s\t2020-01-01T00:00:00Z\n' "$k"; done <<< "$keys"
        else printf '%s\n' "$keys"; fi ;;
    "s3api list-multipart-uploads") echo '{}' ;;
esac
exit 0
EOF
chmod +x "$W/bin/docker" "$W/bin/aws"
export PATH="$W/bin:$PATH"

H="$W/host"   # the "server": projects, other folders
reset() {
    rm -rf "$F" "$H" "$W/state"
    mkdir -p "$F/c" "$F/v" "$F/s3/b" "$H" "$W/state"
    : > "$F/log"
}
# conf <extra lines…> — a config on the template
conf() {
    cp "$REPO/backup.conf.example" "$W/backup.conf"
    cat >> "$W/backup.conf" <<C
PRIMARY_S3_ENDPOINT="http://stand-in"
PRIMARY_S3_BUCKET="b"
PRIMARY_S3_REGION="x"
PRIMARY_S3_ACCESS_KEY="k"
PRIMARY_S3_SECRET_KEY="s"
SCAN_DIRS=""
NOTIFY_ON="none"
MIN_FREE_SPACE_MB=1
WORK_DIR="$W/state/work"
LOG_FILE="$W/state/backup.log"
LOCK_FILE="$W/state/lock"
LAST_RUN_FILE="$W/state/last-run.json"
KNOWN_PROJECTS_FILE="$W/state/known-projects"
C
    printf '%s\n' "$@" >> "$W/backup.conf"
}
# container <id> <project or ""> <state> [image]
container() {
    mkdir -p "$F/c/$1"
    echo "$1-name" > "$F/c/$1/name"; echo "$2" > "$F/c/$1/project"; echo "$H/$2" > "$F/c/$1/dir"
    echo "$3" > "$F/c/$1/state"; echo "${4:-nginx}" > "$F/c/$1/image"
}
project_folder() { mkdir -p "$H/$1"; echo 'services: {}' > "$H/$1/compose.yaml"; echo "${2:-data}" > "$H/$1/data.txt"; }
backup() { "$REPO/docker-backup.sh" -c "$W/backup.conf" "$@" > "$W/out" 2>&1; }
restore() { "$REPO/docker-restore.sh" -c "$W/backup.conf" "$@" < /dev/null > "$W/out" 2>&1; }
state() { cat "$F/c/$1/state"; }
old_ts() { date -d "$1 days ago" +%Y-%m-%d_03-00-00; }
old_copy() { local d; d="$F/s3/b/backups/$1/$(old_ts "$2")"; mkdir -p "$d"; echo old > "$d/$1.tar.gz"; }
copies() { find "$F/s3/b/backups/$1" -name '*.tar.gz' 2>/dev/null | wc -l; }

# ------------------------------------------------------------------------------
section "a failed database dump fails the run, and nothing old of that project is deleted"
reset; conf
project_folder app; project_folder web
container db app running postgres:16; container w web running
for d in 40 41 42 43; do old_copy app "$d"; old_copy web "$d"; done
touch "$F/dumpfail"
backup; rc=$?
check "the run fails (exit $rc)" test "$rc" -ne 0
check "last-run.json says not ok" grep -q '"ok":false' "$W/state/last-run.json"
check "the log names the container" grep -q 'db_dump:db-name' "$W/out"
check "the archive was uploaded all the same" test "$(copies app)" -eq 5
check "no old copy of the failed project is deleted" test "$(copies app)" -eq 5
check "the other project rotated as usual (floor of 3)" test "$(copies web)" -eq 3
a="$(find "$F/s3/b/backups/app" -name 'app__*.tar.gz' | head -n 1)"
check "the archive says what is missing" bash -c 'tar xzf "$1" -O app/metadata.txt | grep -qx "MISSING=db_dump:db-name"' _ "$a"
"$REPO/verify-restore.sh" -c "$W/backup.conf" -p app > "$W/verify" 2>&1; rc=$?
check "verify-restore.sh fails on it" test "$rc" -ne 0
check "and says it is incomplete" grep -q 'INCOMPLETE' "$W/verify"
rm "$F/dumpfail"; sleep 1.1; backup; rc=$?
check "the next good run succeeds" test "$rc" -eq 0
check "and the old copies age out again" test "$(copies app)" -eq 3

section "a failing pre-backup hook fails the run"
reset; conf; project_folder app; container w app running
chmod 755 "$H/app"
printf '#!/bin/sh\nexit 7\n' > "$H/app/pre-backup-hook.sh"; chmod 755 "$H/app/pre-backup-hook.sh"
backup; rc=$?
check "the run fails" test "$rc" -ne 0
check "and names the hook" grep -q 'pre-backup-hook:' "$W/out"

section "--dry-run with hooks: the plan says which run, and runs nothing"
reset; conf; project_folder app; container w app running
mkdir -p "$H/outside"
printf '%s
' "$H/app/files" "$H/outside" /var/run/docker.sock > "$F/c/w/binds"
chmod 755 "$H/app"
printf '#!/bin/sh
touch "%s"
' "$W/hook-ran" > "$H/app/pre-backup-hook.sh"; chmod 755 "$H/app/pre-backup-hook.sh"
printf '#!/bin/sh
exit 0
' > "$H/app/post-backup-hook.sh"; chmod 775 "$H/app/post-backup-hook.sh"
backup --dry-run; rc=$?
check "the plan is made (exit $rc)" test "$rc" -eq 0
check "to its end" grep -q 'DRY-RUN END' "$W/out"
check "a hook of root's will be run" grep -q 'pre-backup-hook.sh will be run' "$W/out"
check "a group-writable one will not" grep -q 'post-backup-hook.sh will NOT be run: .*writable' "$W/out"
check "and no hook ran" test ! -e "$W/hook-ran"
check "a bind inside the project folder is not called skipped" grep -q "$H/app/files (in the project folder)" "$W/out"
check "a blacklisted one is" grep -q '/var/run/docker.sock (skipped: blacklist)' "$W/out"
check "one outside is listed to be copied" bash -c 'grep -F -- "- $1" "$2" | grep -vq skipped' _ "$H/outside" "$W/out"

# ------------------------------------------------------------------------------
section "BACKUP_MODE=stop and pause: only what ran is stopped, and exactly that is brought back"
reset; conf 'BACKUP_MODE="stop"' 'AUTO_DUMP_DATABASES="false"'
project_folder app
container up app running; container down app exited; container held app paused
container solo "" running; container dead "" exited
backup; rc=$?
check "the run succeeds" test "$rc" -eq 0
check "the running ones run again" test "$(state up) $(state solo)" == "running running"
check "a stopped project container stays stopped" test "$(state down)" == exited
check "a stopped standalone container is not started" test "$(state dead)" == exited
check "a paused one stays paused" test "$(state held)" == paused
check "the running standalone one was stopped for the copy" grep -qx 'docker stop solo' "$F/log"
reset; conf 'BACKUP_MODE="pause"' 'AUTO_DUMP_DATABASES="false"'
project_folder app
container up app running; container held app paused
container solo "" running; container mine "" paused
backup; rc=$?
check "pause mode: the run succeeds" test "$rc" -eq 0
check "what it paused runs again" test "$(state up) $(state solo)" == "running running"
check "what was paused before stays paused" test "$(state held) $(state mine)" == "paused paused"

section "a signal while the containers are being stopped"
for kind in project standalone; do
    reset; conf 'BACKUP_MODE="stop"' 'AUTO_DUMP_DATABASES="false"'
    if [[ "$kind" == project ]]; then project_folder app; container c1 app running
    else container c1 "" running; fi
    touch "$F/slowstop"
    "$REPO/docker-backup.sh" -c "$W/backup.conf" > "$W/out" 2>&1 &
    pid=$!
    for _ in $(seq 100); do grep -q '^docker stop' "$F/log" && break; sleep 0.1; done
    kill -TERM "$pid"; wait "$pid"; rc=$?
    check "$kind: the run reports the signal (exit $rc)" test "$rc" -ne 0
    check "$kind: the container runs again" test "$(state c1)" == running
done

# ------------------------------------------------------------------------------
section "restore --dir next to the original: a copy, nothing of the original changes"
# make_backup — a backup of project "app" with a named volume and a bind mount outside the folder
make_backup() {
    reset; conf 'AUTO_DUMP_DATABASES="false"'
    project_folder app "from the backup"
    echo "pgdata" > "$H/app/.compose-volumes"
    mkdir -p "$F/v/app_pgdata" "$H/files"
    echo "volume in the backup" > "$F/v/app_pgdata/f"; echo "bind in the backup" > "$H/files/b"
    container c1 app running
    echo app_pgdata > "$F/c/c1/volumes"; echo "$H/files" > "$F/c/c1/binds"
    printf '[{"Mounts":[{"Type":"bind","Source":"%s"}]}]\n' "$H/files" > "$F/c/c1/inspect.json"
    backup || { bad "the backup for the restore tests"; cat "$W/out"; }
    TS="$(ls "$F/s3/b/backups/app")"
    # time passes: the original moves on
    echo "LIVE" > "$H/app/data.txt"; echo "only live" > "$H/app/new-file"
    echo "LIVE" > "$F/v/app_pgdata/f"; echo "LIVE" > "$H/files/b"
    : > "$F/log"
}
make_backup
restore -p app -t "$TS" -d "$H/app-test" -y; rc=$?
check "exit 0 ($rc)" test "$rc" -eq 0
check "the original folder is untouched" test "$(cat "$H/app/data.txt") $(cat "$H/app/new-file")" == "LIVE only live"
check "nothing was renamed aside" test -z "$(find "$H" -maxdepth 1 -name '*.before-restore-*')"
check "no temporary folder is left" test -z "$(find "$H" -maxdepth 1 -name '.docker-restore.*')"
check "the copy holds the backup's files" test "$(cat "$H/app-test/data.txt")" == "from the backup"
check "the original volume is untouched" test "$(cat "$F/v/app_pgdata/f")" == LIVE
check "the copy got a volume of its own" test "$(cat "$F/v/app-test_pgdata/f")" == "volume in the backup"
check "the bind folder of the original is untouched" test "$(cat "$H/files/b")" == LIVE
check "and is listed as not restored" grep -q "bind mount $H/files" "$W/out"
check "the copy is not started" bash -c '! grep -q "^UP " "$1"' _ "$F/log"

section "restore --dir with a pinned project name"
make_backup
rm -rf "$F/c/c1"
mkdir -p "$W/re" && a="$(find "$F/s3/b/backups/app" -name 'app__*.tar.gz')"
tar xzf "$a" -C "$W/re"; mkdir -p "$W/re/pd"; tar xzf "$W/re/app/project_dir.tar.gz" -C "$W/re/pd"
echo app > "$W/re/pd/app/.compose-name"
tar czf "$W/re/app/project_dir.tar.gz" -C "$W/re/pd" app; tar czf "$a" -C "$W/re" app; rm -f "$a.sha256"
restore -p app -t "$TS" -d "$H/app-test" -y; rc=$?
check "exit 0 ($rc)" test "$rc" -eq 0
check "the live volume of that name is left as it is" test "$(cat "$F/v/app_pgdata/f")" == LIVE
check "and is listed" grep -q 'volume app_pgdata (the volume app_pgdata is already on this host)' "$W/out"
check "the copy is not started" bash -c '! grep -q "^UP " "$1"' _ "$F/log"

section "restore --dir on a host that has nothing of the original: everything, and started"
make_backup
rm -rf "$H/app" "$H/files" "$F/v/app_pgdata" "$F/c/c1"
restore -p app -t "$TS" -d "$H/moved" -y; rc=$?
check "exit 0 ($rc)" test "$rc" -eq 0
check "the files" test "$(cat "$H/moved/data.txt")" == "from the backup"
check "the volume under the new name" test "$(cat "$F/v/moved_pgdata/f")" == "volume in the backup"
check "the bind mount in its place" test "$(cat "$H/files/b")" == "bind in the backup"
check "started" grep -q "^UP in $H/moved " "$F/log"

section "restore in place still replaces, and keeps the previous folder"
make_backup
restore -p app -t "$TS" -y; rc=$?
check "exit 0 ($rc)" test "$rc" -eq 0
check "the folder is from the backup" test "$(cat "$H/app/data.txt")" == "from the backup"
check "the previous one is kept aside" test "$(cat "$H"/app.before-restore-*/new-file)" == "only live"
check "the volume is from the backup" test "$(cat "$F/v/app_pgdata/f")" == "volume in the backup"
check "the bind mount is from the backup" test "$(cat "$H/files/b")" == "bind in the backup"
check "started under its own name" grep -q "^UP in $H/app as app" "$F/log"

section "a project folder that cannot be renamed (something is mounted there) still gets the files"
make_backup
mkdir -p "$W/busy" "$H/app/lost+found"
cat > "$W/busy/mv" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == -T && "$2" == "$DBT_BUSY" ]]; then echo "mv: cannot move '$2': Device or resource busy" >&2; exit 1; fi
exec "$DBT_MV" "$@"
EOF
chmod +x "$W/busy/mv"
inode="$(stat -c %i "$H/app")"
real_mv="$(command -v mv)"   # before PATH has the stand-in
PATH="$W/busy:$PATH" DBT_BUSY="$H/app" DBT_MV="$real_mv" restore -p app -t "$TS" -y; rc=$?
check "exit 0 ($rc)" test "$rc" -eq 0
check "the same folder" test "$(stat -c %i "$H/app")" == "$inode"
check "with the files from the backup" test "$(cat "$H/app/data.txt")" == "from the backup"
check "nothing of the newer state is mixed in" test ! -e "$H/app/new-file"
check "the previous files are inside it, aside" test "$(cat "$H"/app/.before-restore-*/new-file)" == "only live"
check "lost+found stays" test -d "$H/app/lost+found"
check "no temporary folder is left" test -z "$(find "$H" -name '.docker-restore.*')"
check "the volume came back too" test "$(cat "$F/v/app_pgdata/f")" == "volume in the backup"

section "a broken bind archive leaves the folder as it is"
make_backup
a="$(find "$F/s3/b/backups/app" -name 'app__*.tar.gz')"
rm -rf "$W/re"; mkdir -p "$W/re"; tar xzf "$a" -C "$W/re"
for b in "$W"/re/app/binds/*.tar.gz; do echo garbage > "$b"; done
tar czf "$a" -C "$W/re" app; rm -f "$a.sha256"
restore -p app -t "$TS" -y; rc=$?
check "the restore fails" test "$rc" -ne 0
check "the bind folder keeps its data" test "$(cat "$H/files/b")" == LIVE

section "--dir is refused where it cannot mean a copy"
make_backup
project_folder web; container w web running; sleep 1.1; backup
restore -p app,web -t "$TS" -d "$H/x" -y; rc=$?
check "several projects with --dir: refused" test "$rc" -ne 0
check "nothing was restored in place" test "$(cat "$H/app/data.txt")" == LIVE
restore -p app -t "$TS" -d "$H/x" --only-volume app_pgdata -y; rc=$?
check "--only-volume with --dir: refused" test "$rc" -ne 0
check "the volume is untouched" test "$(cat "$F/v/app_pgdata/f")" == LIVE
restore -p app -t "$TS" -d "$H" -y; rc=$?
check "a --dir that holds the original: refused" test "$rc" -ne 0
check "the original stays" test "$(cat "$H/app/data.txt")" == LIVE

# ------------------------------------------------------------------------------
section "uninstall.sh --purge-s3 is never unattended"
reset; conf
mkdir -p "$W/inst" && cp "$REPO"/*.sh "$REPO/backup.conf.example" "$W/inst/"; cp "$W/backup.conf" "$W/inst/"
old_copy app 1
"$REPO/uninstall.sh" -t "$W/inst" --purge-s3 -y < /dev/null > "$W/out" 2>&1; rc=$?
check "refused ($rc)" test "$rc" -ne 0
check "the backups are there" test "$(copies app)" -eq 1
check "no delete reached the storage" bash -c '! grep -q " s3 rm " "$1"' _ "$F/log"
check "nothing was removed" test -f "$W/inst/docker-backup.sh"

# ------------------------------------------------------------------------------
section "one bucket, several servers: only this server's gone projects age out"
(
    source "$REPO/lib.sh"
    plan() {
        local p d
        for p in mine gone theirs held; do
            for d in 40 41 42 43; do printf 'backups/%s/%s/f.tar.gz\t2020-01-01T00:00:00Z\n' "$p" "$(old_ts "$d")"; done
        done | BACKUP_PREFIX=backups RETENTION_DAYS=30 KEEP_MIN_BACKUPS=3 GFS_ENABLED=false plan_rotation
    }
    ROTATION_LIVE_PROJECTS=$'mine\nheld' ROTATION_KNOWN_PROJECTS=$'mine\ngone\nheld' ROTATION_HELD_PROJECTS=$'held\n' plan > "$W/plan"
)
deleted() { grep -c "^DELETE.backups/$1/" "$W/plan"; }
check "a live project keeps its floor" test "$(deleted mine)" -eq 1
check "a project removed from this server ages out" test "$(deleted gone)" -eq 4
check "another server's project is left alone" test "$(deleted theirs)" -eq 0
check "a project that failed in this run keeps everything" test "$(deleted held)" -eq 0

reset; conf; project_folder app; container c1 app running
old_copy theirs 90; old_copy theirs 91
backup; rc=$?
check "a run: exit 0 ($rc)" test "$rc" -eq 0
check "the other server's copies are still there" test "$(copies theirs)" -eq 2
check "the log says they are left alone" grep -q 'never backed up by this server: theirs' "$W/out"
check "this server's projects are remembered" grep -qx app "$W/state/known-projects"
rm -rf "$F/c/c1" "$H/app"; project_folder web; container w web running
for d in 40 41; do old_copy app "$d"; done
sleep 1.1; backup
check "after the project is removed, its old copies age out" test "$(copies app)" -eq 1

# ------------------------------------------------------------------------------
section "BIND_BLACKLIST_REGEX: a folder name ends at /"
OLD='^/$|^/proc|^/sys|^/dev|^/var/run|^/run|^/var/lib/docker|^/lib/modules|^/etc/localtime|^/etc/timezone|\.sock$'
# regex_of <configured value> — what the scripts end up with
regex_of() { BIND_BLACKLIST_REGEX="$1" bash -c 'source "$1/lib.sh"; printf %s "$BIND_BLACKLIST_REGEX"' _ "$REPO"; }
template="$(bash -c 'source "$1/backup.conf.example"; printf %s "$BIND_BLACKLIST_REGEX"' _ "$REPO")"
check "the template holds the default" test "$template" == "$(regex_of "")"
for value in "" "$OLD" "$OLD|^/mine"; do
    rx="$(regex_of "$value")"
    for p in /devdata /development/app /runner/cache /system-files /processed /var/lib/docker-data /srv/data; do
        if grep -Eq "$rx" <<< "$p"; then bad "$p is left out (configured: ${value:-nothing})"; else ok "$p is backed up"; fi
    done
    for p in / /proc /proc/1 /sys /dev /dev/shm /run /run/x /var/run /var/lib/docker /var/lib/docker/volumes /lib/modules /etc/localtime /etc/timezone /x/docker.sock; do
        check "$p is left out" grep -Eq "$rx" <<< "$p"
    done
done
check "a pattern the user appended stays" grep -Eq "$(regex_of "$OLD|^/mine")" <<< /mine/x
check "a value of the user's own is left as written" test "$(regex_of '^/only')" == '^/only'

# ------------------------------------------------------------------------------
section "two folders with one name: said out loud"
reset; mkdir -p "$H/scan/a/shop" "$H/scan/b/shop"
echo 'services: {}' > "$H/scan/a/shop/compose.yaml"; echo 'services: {}' > "$H/scan/b/shop/compose.yaml"
conf "SCAN_DIRS=\"$H/scan\""
backup -n
check "the second folder is named as not backed up" grep -Eq "NOT backed up: $H/scan/[ab]/shop" "$W/out"

# ------------------------------------------------------------------------------
section "crontab: only our lines go"
eval "$(sed -n '/^cron_our_lines() {/,/^}/p;/^cron_without_ours() {/,/^}/p' "$REPO/uninstall.sh")"
TARGET_DIR=/opt/docker-backup-s3
crontab() { cat "$W/crontab"; }
cat > "$W/crontab" <<'EOF'
5 5 * * * /usr/local/bin/my-docker-backup.sh
6 6 * * * rsync -a /srv/docker-backup/ other:/x
# === Docker backup ===
0 3 * * * /opt/docker-backup-s3/docker-backup.sh
# === /Docker backup ===
0 7 * * * /opt/docker-backup-s3/verify-restore.sh --quick
8 8 * * * /usr/bin/true
EOF
rest="$(cron_without_ours)"
check "the admin's lines stay" test "$(grep -c -e my-docker-backup -e rsync -e /usr/bin/true <<< "$rest")" -eq 3
check "ours are gone" bash -c '! grep -q "/opt/docker-backup-s3/" <<< "$1"' _ "$rest"
printf '# === Docker backup ===\n1 1 * * * /usr/bin/kept\n' > "$W/crontab"
check "a block without its end marker takes nothing with it" grep -q /usr/bin/kept <<< "$(cron_without_ours)"
eval "$(sed -n '/^crontab_without_ours() {/,/^}/p' "$REPO/setup-cron.sh")"
BACKUP_SCRIPT=/opt/docker-backup-s3/docker-backup.sh
printf '5 5 * * * /usr/local/bin/my-docker-backup.sh\n0 3 * * * %s\n' "$BACKUP_SCRIPT" > "$W/crontab"
check "setup-cron.sh: the admin's script of a similar name stays" test "$(crontab_without_ours)" == "5 5 * * * /usr/local/bin/my-docker-backup.sh"
unset -f crontab

finish
