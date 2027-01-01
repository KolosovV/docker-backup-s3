#!/usr/bin/env bash
# shellcheck disable=SC2034 # the variables are read by the code under test (sourced or eval-ed)
# Pure functions of lib.sh / docker-backup.sh that need no Docker: paths, packing, bind names.
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"
source "$REPO/lib.sh"
LOG_FILE="$W/log"

section "path_within"
check "the directory itself" path_within /opt/app /opt/app
check "a path inside" path_within /opt/app/data /opt/app
check "a trailing slash" path_within /opt/app/ /opt/app
if path_within /opt/app-data /opt/app; then bad "/opt/app-data counted as inside /opt/app"; else ok "a sibling is outside"; fi
if path_within /x ""; then bad "an empty dir matched"; else ok "an empty dir matches nothing"; fi

section "tar_gz: compression level and exit codes"
eval "$(sed -n '/^tar_gz() {/,/^}/p' "$REPO/docker-backup.sh")"
mkdir -p "$W/src/a"
head -c 200000 /dev/urandom > "$W/src/a/f"
yes hello | head -c 2000000 > "$W/src/a/text"
COMPRESS_LEVEL=1; tar_gz "$W/l1.tar.gz" -C "$W/src" a; rc1=$?
COMPRESS_LEVEL=9; tar_gz "$W/l9.tar.gz" -C "$W/src" a; rc9=$?
check "exit code 0 at levels 1 and 9" test "$rc1$rc9" == "00"
s1=$(stat -c %s "$W/l1.tar.gz"); s9=$(stat -c %s "$W/l9.tar.gz")
check "level 9 ($s9) is smaller than level 1 ($s1)" test "$s9" -lt "$s1"
tar tzf "$W/l9.tar.gz" > "$W/list"
check "the archive is readable" grep -qx 'a/text' "$W/list"
COMPRESS_LEVEL=6; tar_gz "$W/miss.tar.gz" -C "$W/src" nope 2>/dev/null; rc=$?
check "a missing path is an error (rc $rc)" test "$rc" -ge 2

section "BIND_EXCLUDE_PATHS with two paths"
eval "$(sed -n '/^backup_bind_mount() {/,/^}/p' "$REPO/docker-backup.sh")"
mkdir -p "$W/bind/keep" "$W/bind/skip1" "$W/bind/skip2" "$W/out"
echo k > "$W/bind/keep/x"; echo s > "$W/bind/skip1/x"; echo s > "$W/bind/skip2/x"
BIND_EXCLUDE_PATHS="$W/bind/skip1 $W/bind/skip2"
backup_bind_mount "$W/bind" "$W/out" 1 "" >/dev/null 2>&1
tar tzf "$W"/out/bind_1_*.tar.gz > "$W/blist"
check "the kept folder is archived" grep -q 'bind/keep/x' "$W/blist"
if grep -q 'skip1\|skip2' "$W/blist"; then bad "excluded folders were archived"; else ok "both excluded folders left out"; fi

section "WORK_DIR and hooks: only what no one but root can change"
WORK_DIR="$W/wd"; work_dir_ready; rc=$?
check "a new WORK_DIR is made, 700" test "$rc:$(stat -c %a "$W/wd")" == "0:700"
chmod 755 "$W/wd"; work_dir_ready
check "an existing one of ours is set to 700" test "$(stat -c %a "$W/wd")" == 700
ln -s "$W/wd" "$W/wd-link"; WORK_DIR="$W/wd-link"
if work_dir_ready; then bad "a link as WORK_DIR was used"; else ok "a link as WORK_DIR stops: $WORK_DIR_ERR"; fi
eval "$(sed -n '/^hook_trusted() {/,/^}/p' "$REPO/docker-backup.sh")"
mkdir -p "$W/hp"; chmod 755 "$W/hp"; printf '#!/bin/sh\n' > "$W/hp/pre-backup-hook.sh"; chmod 755 "$W/hp/pre-backup-hook.sh"
check "a hook of ours in a folder of ours runs" hook_trusted "$W/hp/pre-backup-hook.sh"
chmod 775 "$W/hp/pre-backup-hook.sh"
if hook_trusted "$W/hp/pre-backup-hook.sh"; then bad "a group-writable hook ran"; else ok "a group-writable hook does not run"; fi
chmod 755 "$W/hp/pre-backup-hook.sh"; chmod 777 "$W/hp"
if hook_trusted "$W/hp/pre-backup-hook.sh"; then bad "a hook in a folder anyone writes to ran"; else ok "nor one in a folder anyone can write to"; fi
chmod 755 "$W/hp"; ln -s "$W/hp/pre-backup-hook.sh" "$W/hp/post-backup-hook.sh"
if hook_trusted "$W/hp/post-backup-hook.sh"; then bad "a hook that is a link ran"; else ok "nor a link"; fi
if [[ "$(id -u)" == 0 ]]; then
    chown 65534 "$W/hp/pre-backup-hook.sh"
    if hook_trusted "$W/hp/pre-backup-hook.sh"; then bad "another user's hook ran as root"; else ok "nor another user's (a home folder in SCAN_DIRS)"; fi
    mkdir -p "$W/wd-other"; chown 65534 "$W/wd-other"; WORK_DIR="$W/wd-other"
    if work_dir_ready; then bad "another user's WORK_DIR was used"; else ok "another user's WORK_DIR stops"; fi
fi
WORK_DIR="$W/wd"

section "bind archive name → path (docker-restore.sh)"
# The matching rule from docker-restore.sh: the longest BIND_MAP key the archive name ends with.
eval "$(sed -n '/^bind_target_for() {/,/^}/p' "$REPO/docker-restore.sh")"
declare -A BIND_MAP=([srv_www]=/srv/www [data]=/data [srv_www_html]=/srv/www/html)
check "project bind_1_srv_www" test "$(bind_target_for bind_1_srv_www)" == /srv/www
check "standalone bind_nginx_2_srv_www" test "$(bind_target_for bind_nginx_2_srv_www)" == /srv/www
check "the longest match wins" test "$(bind_target_for bind_3_srv_www_html)" == /srv/www/html
check "an unknown name stays unknown" test -z "$(bind_target_for bind_1_other)"

section "sync-s3.sh listing: aws warnings are not object keys"
eval "$(sed -n '/^_clean_aws_err() {/,/^}/p; /^list_bucket() {/,/^}/p' "$REPO/sync-s3.sh")"
S3_OPTS=(); BACKUP_PREFIX=it
aws() { echo "Invalid -W option ignored: invalid module name: 'urllib3.exceptions'" >&2
        printf 'it/p/1/a.tar.gz\t10\nit/p/1/\t0\n'; }
check "only the real key, no warning, no folder marker" test "$(list_bucket b)" == $'it/p/1/a.tar.gz\t10'
aws() { echo "An error occurred (NoSuchBucket) when calling ListObjectsV2" >&2; return 254; }
list_bucket b > "$W/lb" 2>&1; rc=$?
check "a listing error keeps its exit code" test "$rc" -eq 254
check "and says why" grep -q 'NoSuchBucket' "$W/lb"
unset -f aws

section "conf_duplicates: a setting given twice"
printf 'A=1\nENCRYPT_BACKUPS="true"\n# ENCRYPT_BACKUPS="no, a comment"\nexport ENCRYPT_BACKUPS="false"  # tail\nNOTIFY_NAME="v"\nNOTIFY_NAME=""\n' > "$W/dup.conf"
printf 'SCAN_DIRS="/opt /srv"\nSCAN_DIRS="/a b"\n' >> "$W/dup.conf"
d="$(conf_duplicates "$W/dup.conf" "$REPO/backup.conf.example")"
check "ENCRYPT_BACKUPS: the user's true lost to the default false further down" \
    grep -qx $'ENCRYPT_BACKUPS\t4\t"false"\t2\t"true"\t1' <<< "$d"
check "NOTIFY_NAME: the user's name lost to the default empty one" grep -qx $'NOTIFY_NAME\t6\t""\t5\t"v"\t1' <<< "$d"
check "an override at the end is a duplicate, not a lost value" grep -qx $'SCAN_DIRS\t8\t"/a b"\t7\t"/opt /srv"\t0' <<< "$d"
check "a single setting is not reported" bash -c '! grep -q "^A" <<< "$1"' _ "$d"
check "the template has no duplicates" test -z "$(conf_duplicates "$REPO/backup.conf.example")"

section "verify-restore.sh: what made a DB dump"
eval "$(sed -n '/^dump_kind() {/,/^}/p' "$REPO/verify-restore.sh")"
big() { yes "INSERT INTO t VALUES (1,'some row to make the dump big');" | head -n 60000; }
{ printf '/*M!999999\\- enable the sandbox mode */ \n-- MariaDB dump 10.19  Distrib 10.11.19-MariaDB, for debian-linux-gnu (x86_64)\n--\n'; big; } | gzip > "$W/mariadb_new.sql.gz"
{ printf -- '-- MySQL dump 10.13  Distrib 8.0.36, for Linux (x86_64)\n--\n-- Host: localhost\n'; big; } | gzip > "$W/mysql.sql.gz"
{ printf -- '--\n-- PostgreSQL database cluster dump\n--\n'; big; } | gzip > "$W/pg.sql.gz"
{ printf 'hello\nnot a dump\n'; big; } | gzip > "$W/junk.sql.gz"
check "MariaDB 10.11.8+ (the sandbox line first, a 2 MB dump)" test "$(dump_kind "$W/mariadb_new.sql.gz")" == mysql
check "MySQL" test "$(dump_kind "$W/mysql.sql.gz")" == mysql
check "PostgreSQL (pg_dumpall)" test "$(dump_kind "$W/pg.sql.gz")" == postgres
check "something else" test "$(dump_kind "$W/junk.sql.gz")" == unknown

section "aws_upload: transient storage errors are retried, parts are cleaned up"
S3_OPTS=(); S3_UPLOAD_RETRY_DELAY=0; echo data > "$W/up.bin"
: > "$W/aws.calls"
# The fake aws: "s3 cp" fails while $W/fails holds a count above 0, with the message in $W/msg
aws() {
    echo "$1 $2 ${*: -1}" >> "$W/aws.calls"
    case "$1 $2" in
        "s3 cp")
            local left; left="$(cat "$W/fails")"
            if (( left > 0 )); then echo $((left - 1)) > "$W/fails"; cat "$W/msg" >&2; return 1; fi ;;
        "s3api list-multipart-uploads")
            echo '{"Uploads":[{"Key":"p/k.tar.gz","UploadId":"U1"},{"Key":"p/k.tar.gz.sha256","UploadId":"U2"}]}' ;;
    esac
    return 0
}
abort_ids() { grep -c '^s3api abort-multipart-upload' "$W/aws.calls"; }
cps() { grep -c '^s3 cp' "$W/aws.calls"; }
echo 'upload failed: An error occurred (OperationAborted) when calling the UploadPart operation: A conflicting conditional operation is currently in progress against this resource. Try again.' > "$W/msg"

echo 1 > "$W/fails"; : > "$W/aws.calls"
aws_upload "$W/up.bin" s3://b/p/k.tar.gz 2> "$W/up.err"; rc=$?
check "OperationAborted once, then fine: success" test "$rc" -eq 0
check "two attempts" test "$(cps)" -eq 2
check "it says it tries again" grep -q 'OperationAborted) — trying again in 0 s (2/3)' "$W/up.err"
check "the unfinished upload of THIS key was aborted (U1), not the other key's (U2)" \
    test "$(grep '^s3api abort-multipart-upload' "$W/aws.calls" | tr '\n' ' ')" == "s3api abort-multipart-upload U1 "

echo 9 > "$W/fails"; : > "$W/aws.calls"
aws_upload "$W/up.bin" s3://b/p/k.tar.gz 2> "$W/up.err"; rc=$?
check "always busy: fails after 3 attempts" test "$rc:$(cps)" == "1:3"
check "and leaves no parts behind (aborted after each try)" test "$(abort_ids)" -eq 3

echo 'An error occurred (AccessDenied) when calling the PutObject operation: Access Denied' > "$W/msg"
echo 1 > "$W/fails"; : > "$W/aws.calls"
aws_upload "$W/up.bin" s3://b/p/k.tar.gz 2> "$W/up.err"; rc=$?
check "AccessDenied is not retried" test "$rc:$(cps)" == "1:1"

# aws_rm: the same fake, "s3 rm" fails while $W/fails is above 0
aws() {
    echo "$1 $2 ${*: -1}" >> "$W/aws.calls"
    if [[ "$1 $2" == "s3 rm" ]]; then
        local left; left="$(cat "$W/fails")"
        if (( left > 0 )); then echo $((left - 1)) > "$W/fails"; cat "$W/msg" >&2; return 1; fi
        echo "delete: ${*: -1}"
    fi
    return 0
}
rms() { grep -c '^s3 rm' "$W/aws.calls"; }
echo 'delete failed: s3://b/p/old.tar.gz An error occurred (OperationAborted) when calling the DeleteObject operation: A conflicting conditional operation is currently in progress against this resource. Try again.' > "$W/msg"
echo 1 > "$W/fails"; : > "$W/aws.calls"
aws_rm s3://b/p/old.tar.gz > "$W/rm.out" 2> "$W/rm.err"; rc=$?
check "aws_rm: OperationAborted once, then deleted" test "$rc:$(rms)" == "0:2"
check "aws_rm: quiet on success" test ! -s "$W/rm.out" -a ! -s "$W/rm.err"
echo 9 > "$W/fails"; : > "$W/aws.calls"
aws_rm s3://b/p/old.tar.gz 2> "$W/rm.err"; rc=$?
check "aws_rm: always busy — fails after 3 attempts" test "$rc:$(rms)" == "1:3"
check "aws_rm: and says why" grep -q 'OperationAborted' "$W/rm.err"
echo 'An error occurred (AccessDenied) when calling the DeleteObject operation: Access Denied' > "$W/msg"
echo 1 > "$W/fails"; : > "$W/aws.calls"
aws_rm s3://b/p/old.tar.gz 2>/dev/null; rc=$?
check "aws_rm: AccessDenied is not retried" test "$rc:$(rms)" == "1:1"
unset -f aws

check "transient: SlowDown" s3_transient "An error occurred (SlowDown) when calling the PutObject operation"
check "transient: connection reset" s3_transient "Connection was closed before we received a valid response"
check "transient: 503" s3_transient "An error occurred (503) when calling the UploadPart operation: Service Unavailable"
if s3_transient "An error occurred (NoSuchBucket) when calling the PutObject operation"; then bad "NoSuchBucket taken as transient"
else ok "not transient: NoSuchBucket"; fi
if s3_transient "An error occurred (SignatureDoesNotMatch) when calling the PutObject operation"; then bad "a bad key taken as transient"
else ok "not transient: SignatureDoesNotMatch"; fi

section "the region is required"
PRIMARY_S3_ACCESS_KEY=k; PRIMARY_S3_SECRET_KEY=s; PRIMARY_S3_ENDPOINT=https://s3.example.com; PRIMARY_S3_BUCKET=b
PRIMARY_S3_REGION=""
if s3_complete primary; then bad "a storage without a region counted as complete"; else ok "no region: not complete"; fi
PRIMARY_S3_REGION=eu-1
check "with a region: complete" s3_complete primary

section "Object Lock: checksums for that storage only"
SECONDARY_S3_ENABLED=true SECONDARY_S3_ACCESS_KEY=k2 SECONDARY_S3_SECRET_KEY=s2 SECONDARY_S3_ENDPOINT=https://s3.example.org
SECONDARY_S3_BUCKET=b2 SECONDARY_S3_REGION=eu-2 SECONDARY_S3_OBJECT_LOCK=true
_aws_setup primary
check "an ordinary storage: only where required" test "$AWS_REQUEST_CHECKSUM_CALCULATION" == when_required
_aws_setup secondary
check "a storage with Object Lock: aws sends its checksums" test "$AWS_REQUEST_CHECKSUM_CALCULATION" == when_supported
_aws_setup primary
check "and back for the next one" test "$AWS_REQUEST_CHECKSUM_CALCULATION" == when_required
unset SECONDARY_S3_ENABLED SECONDARY_S3_ACCESS_KEY SECONDARY_S3_SECRET_KEY SECONDARY_S3_ENDPOINT SECONDARY_S3_BUCKET SECONDARY_S3_REGION SECONDARY_S3_OBJECT_LOCK

section "Ctrl+C stops a script (aws-cli catches it and exits with an ordinary error)"
if command -v setsid >/dev/null 2>&1; then
    # The child stands in for aws: it catches SIGINT and exits 1. Ctrl+C reaches the whole process group.
    cat > "$W/int.sh" <<'EOF'
touch "$1/int.conf"; source "$1/int.conf"; source "$2/lib.sh"
( sleep 0.3; kill -INT -$$ ) &
sh -c 'trap "exit 1" INT; sleep 3 & wait'
echo "went on"
EOF
    out="$(setsid bash "$W/int.sh" "$W" "$REPO" 2>&1)"; rc=$?
    check "the script stops (code 130)" test "$rc" -eq 130
    check "and does not go on to the next check" test -z "$out"
else
    ok "SKIP: no setsid"
fi

section "a backup's age, by the calendar"
check "this morning: today" test "$(ts_age "$(date +%F)_00-00-01")" == today
check "late last night: yesterday" test "$(ts_age "$(date -d yesterday +%F)_23-59-59")" == yesterday
check "early yesterday: yesterday" test "$(ts_age "$(date -d yesterday +%F)_00-00-01")" == yesterday
check "a week ago: 7 days ago" test "$(ts_age "$(date -d '7 days ago' +%F)_12-00-00")" == "7 days ago"
check "not a date: code 1" bash -c 'source "$1/lib.sh"; ! ts_age None' _ "$REPO"

section "logs.sh filters (plain awk)"
y="$(date -d yesterday +%Y-%m-%d)"; t="$(date +%Y-%m-%d)"
cat > "$W/b.log" <<EOF
[$y 22:00:01] 🚀 Starting Docker backup. Timestamp: old
delete failed: s3://b/old An error occurred (OperationAborted) when calling the DeleteObject operation
[$y 22:00:02] ⚠ Could not delete backups/old
[$t 00:00:01] 🚀 Starting Docker backup. Timestamp: new
[$t 00:01:00]   📊 Auto-dump: 2 succeeded, 0 failed
tar: ./private/error: socket ignored
upload failed: x to s3://b/new An error occurred (UploadPart)
[$t 00:02:00] ❌   Upload to secondary S3 failed
EOF
printf 'LOG_FILE="%s"\n' "$W/b.log" > "$W/logs.conf"
out="$(bash "$REPO/logs.sh" -c "$W/logs.conf" -b -e -s today 2>&1)"; rc=$?
check "-e -s today runs" test "$rc" -eq 0
check "today's error and the aws text under it" grep -q 'upload failed: x' <<< "$out"
check "not yesterday's" bash -c '! grep -q "backups/old" <<< "$1"' _ "$out"
check "\"0 failed\" and \"socket ignored\" are not errors" bash -c '! grep -qE "0 failed|socket ignored" <<< "$1"' _ "$out"
out="$(bash "$REPO/logs.sh" -c "$W/logs.conf" -b -e -p nothing-like-this 2>&1)"; rc=$?
check "no matches is not a failure" test "$rc" -eq 0

# Right after logrotate: the log is empty, last night's run is in .1, an older week in .2.gz
mv "$W/b.log" "$W/b.log.1"; : > "$W/b.log"
printf '[2000-01-01 22:00:01] 🚀 Starting Docker backup. Timestamp: ancient\n[2000-01-01 22:00:02] ❌ ancient error\n' \
    | gzip > "$W/b.log.2.gz"
out="$(bash "$REPO/logs.sh" -c "$W/logs.conf" -b -e -s yesterday 2>&1)"
check "after a rotation: -e -s yesterday still finds last night's errors (in .1)" grep -q 'Upload to secondary S3 failed' <<< "$out"
check "and leaves out what --since excludes (.2.gz)" bash -c '! grep -q "ancient" <<< "$1"' _ "$out"
out="$(bash "$REPO/logs.sh" -c "$W/logs.conf" -b -e -n 0 2>&1)"
check "-n 0: the older rotated parts too" grep -q 'ancient error' <<< "$out"
out="$(bash "$REPO/logs.sh" -c "$W/logs.conf" -b -l 2>&1)"
check "-l: the last run, from .1" grep -q 'Timestamp: new' <<< "$out"
out="$(bash "$REPO/status.sh" -c "$W/logs.conf" 2>&1 || true)"
check "status: says the log was just rotated" grep -q 'just rotated' <<< "$out"
check "status: the errors of last night's run" grep -q 'Upload to secondary S3 failed' <<< "$out"
check "status: \"0 failed\" is not an error" bash -c '! grep -q "0 failed" <<< "$1"' _ "$out"
c=$'\033[1m\033[34m'; r=$'\033[0m'
cat > "$W/b.log" <<EOF
[$t 22:10:00] ${c}===================================================================${r}
[$t 22:10:00] ✅ Backup finished. Timestamp: ${t}_22-00-01
[$t 22:10:00]     Projects:  3/3
[$t 22:10:00]     Time:      10m 0s
[$t 22:10:00] ${c}===================================================================${r}

EOF
out="$(bash "$REPO/status.sh" -c "$W/logs.conf" 2>&1 || true)"
check "status: a finished run shows its result line, not the separator" grep -q "└ .*Backup finished. Timestamp: ${t}_22-00-01" <<< "$out"
printf '[%s 22:01:00]   📦 Project: web\n' "$t" >> "$W/b.log"
out="$(bash "$REPO/status.sh" -c "$W/logs.conf" 2>&1 || true)"
check "status: a run under way shows its latest line" grep -q "└ .*Project: web" <<< "$out"

section "GPG: a passphrase or a public key"
if command -v gpg >/dev/null 2>&1; then
    # A keyring of the test's own: root's is left alone
    export GNUPGHOME="$W/gnupg-maker"; mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
    gpg --batch --passphrase '' --quick-gen-key "backups@example.test" default default never >/dev/null 2>&1
    gpg --batch --export --armor backups@example.test > "$W/k.pub.asc"
    gpg --batch --pinentry-mode loopback --passphrase '' --export-secret-keys --armor backups@example.test > "$W/k.sec.asc"
    gpgconf --kill gpg-agent >/dev/null 2>&1
    export GNUPGHOME="$W/gnupg-host"; mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"   # the backup host: no keys at all
    printf 'secret-pass' > "$W/pass"; chmod 600 "$W/pass"
    GPG_PASSPHRASE_FILE="$W/pass"
    echo "symmetric" > "$W/s.txt"; encrypt_file "$W/s.txt" >/dev/null
    check "a passphrase archive" test "$(gpg_kind "$W/s.txt.gpg")" == symmetric

    GPG_RECIPIENT_FILE="$W/k.pub.asc"; GPG_PASSPHRASE_FILE="$W/nope"
    check "public key: no passphrase file needed to encrypt" gpg_enc_check
    echo "public" > "$W/p.txt"; out="$(encrypt_file "$W/p.txt")"
    check "public key: encrypted, the plain file gone" bash -c '[[ -f "$1" && ! -f "$2" ]]' _ "$out" "$W/p.txt"
    check "a public-key archive" test "$(gpg_kind "$W/p.txt.gpg")" == pubkey
    check "nothing imported into this host's keyring" test -z "$(gpg --batch --list-keys --with-colons 2>/dev/null | grep '^pub')"
    if gpg_can_decrypt; then bad "the host counts as able to decrypt"; else ok "the host cannot decrypt — no secret key"; fi
    if (decrypt_file "$W/p.txt.gpg") >/dev/null 2>&1; then bad "decrypted without the secret key"; else ok "no secret key — no decryption"; fi

    GPG_SECRET_KEY_FILE="$W/k.sec.asc"
    check "with GPG_SECRET_KEY_FILE it can" gpg_can_decrypt
    rm -f "$W/p.txt"; decrypt_file "$W/p.txt.gpg" >/dev/null 2>&1
    check "and decrypts" test "$(cat "$W/p.txt" 2>/dev/null)" == public
    check "the secret key is not left in a keyring" test -z "$(gpg --batch --list-secret-keys --with-colons 2>/dev/null | grep '^sec')"
    check "its throwaway keyring is gone" bash -c '! ls -d "${TMPDIR:-/tmp}"/dbgpg.* >/dev/null 2>&1'
    GPG_PASSPHRASE_FILE="$W/pass"; rm -f "$W/s.txt"; decrypt_file "$W/s.txt.gpg" >/dev/null 2>&1
    check "an old passphrase archive still opens next to it" test "$(cat "$W/s.txt" 2>/dev/null)" == symmetric
    out="$(printf 'stream' | gpg_enc -o - | gpg_dec 2>/dev/null)"
    check "as a stream (remote database dumps)" test "$out" == stream
    GPG_RECIPIENT_FILE="$W/none.asc"
    check "a missing public key file is reported" bash -c 'source "$1/lib.sh"; GPG_RECIPIENT_FILE="$2"; [[ "$(gpg_enc_check)" == "Cannot read the public key file $2" ]]' _ "$REPO" "$W/none.asc"
    unset GPG_RECIPIENT_FILE GPG_SECRET_KEY_FILE GPG_PASSPHRASE_FILE GNUPGHOME
else
    echo "   SKIP: no gpg"
fi

section "helpers"
check "join_list: one line, comma-separated (IFS has a newline here)" test "$(join_list a b 'c d')" == "a, b, c d"
check "join_list: one item" test "$(join_list solo)" == "solo"
check "plural 1" test "$(plural 1 project projects)" == project
check "plural 2" test "$(plural 2 project projects)" == projects
check "html_esc" test "$(html_esc 'a<b>&c')" == 'a&lt;b&gt;&amp;c'
check "html_plain" test "$(html_plain '<b>a&amp;b</b> &lt;x&gt;')" == 'a&b <x>'
check "s3_host" test "$(s3_host https://s3.example.com/path)" == s3.example.com
check "fmt_duration 59" test "$(fmt_duration 59)" == 59s
check "fmt_duration 3725" test "$(fmt_duration 3725)" == "1h 02m 05s"
check "s3_label secondary title" test "$(s3_label secondary title)" == "Secondary S3"


section "WORK_DIR private to the run (PrivateTmp): Docker would not see it"
printf '%s\n' '10 1 8:1 /var/tmp/systemd-private-ab-cronie.service-x/tmp /var/tmp rw - ext4 /dev/sda1 rw' \
    '11 1 8:1 / / rw - ext4 /dev/sda1 rw' > "$W/mi-private"
echo '11 1 8:1 / / rw - ext4 /dev/sda1 rw' > "$W/mi-plain"
check "in a private /var/tmp" env MOUNTINFO="$W/mi-private" bash -c 'source "$1"; private_tmp /var/tmp/docker-backup' _ "$REPO/lib.sh"
check "the config's WORK_DIR is replaced" env MOUNTINFO="$W/mi-private" bash -c 'WORK_DIR=/var/tmp/x; source "$1"; [[ $WORK_DIR == /var/lib/docker-backup/work && -n $WORK_DIR_NOTE ]]' _ "$REPO/lib.sh"
check "one outside it stays" env MOUNTINFO="$W/mi-private" bash -c 'WORK_DIR=/data/x; source "$1"; [[ $WORK_DIR == /data/x && -z $WORK_DIR_NOTE ]]' _ "$REPO/lib.sh"
check "without PrivateTmp it stays" env MOUNTINFO="$W/mi-plain" bash -c 'WORK_DIR=/var/tmp/x; source "$1"; [[ $WORK_DIR == /var/tmp/x ]]' _ "$REPO/lib.sh"
finish
