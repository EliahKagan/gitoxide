#!/usr/bin/env bash
# Usage: crash.sh <binary>   (as root)
set -euo pipefail
bin=$1 work=$(mktemp -d) trials=5
img=$work/img mnt=$work/mnt
mkdir "$mnt"
export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@b GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a@b

setup() { # <mount options>
    rm -f "$img"; truncate -s 128M "$img"; mkfs.ext4 -q -F "$img"
    mount -o "loop,$1" "$img" "$mnt"
    git init -q -b main "$mnt/r"
    git -C "$mnt/r" commit -q --allow-empty -m init
    git -C "$mnt/r" branch topic
    git -C "$mnt/r" remote add origin https://example.com/repo.git
    git -C "$mnt/r" config branch.topic.remote origin
    git -C "$mnt/r" config branch.topic.merge refs/heads/topic
    sync
}

echo "== crash after the edit: $(uname -r)"
for opts in data=writeback,nodelalloc data=ordered; do
  for op in edit delete-branch git-config; do
    nul=0 old=0 new=0 other=0
    for _ in $(seq "$trials"); do
        setup "$opts"
        before=$(sha256sum < "$mnt/r/.git/config")
        case $op in
            git-config) git -C "$mnt/r" config gitbutler.target refs/remotes/origin/main ;;
            *) "$bin" "$op" "$mnt/r" 2>/dev/null ;;
        esac
        expected=$(sha256sum < "$mnt/r/.git/config")
        [ "$before" != "$expected" ] || { echo "edit had no effect"; exit 1; }
        # EXT4_IOC_SHUTDOWN with EXT4_GOING_FLAGS_LOGFLUSH
        python3 -c 'import fcntl,os,struct,sys
fcntl.ioctl(os.open(sys.argv[1], os.O_RDONLY), 0x8004587D, struct.pack("I", 1))' "$mnt"
        umount "$mnt"; mount -o "loop,$opts" "$img" "$mnt"
        size=$(stat -c %s "$mnt/r/.git/config")
        nonnul=$(tr -d '\0' < "$mnt/r/.git/config" | wc -c)
        after=$(sha256sum < "$mnt/r/.git/config")
        if [ "$after" = "$expected" ]; then new=$((new+1))
        elif [ "$after" = "$before" ]; then old=$((old+1))
        elif [ "$size" -gt 0 ] && [ "$nonnul" = 0 ]; then nul=$((nul+1))
        else other=$((other+1)); fi
        umount "$mnt"
    done
    echo "RESULT $opts $op: all-NUL=$nul old=$old new=$new other=$other of $trials"
  done
done

echo "== syscall order"
setup data=ordered
strace -f -e trace=fsync,fdatasync,rename,renameat,renameat2 "$bin" edit "$mnt/r" 2>&1 | grep -E 'sync|rename|took' || true
umount "$mnt"
for err in EIO ENOSPC EINVAL; do
    echo "== fsync fails with $err"
    setup data=ordered
    rc=0; strace -f -e trace=fsync,rename -e inject=fsync:error=$err "$bin" edit "$mnt/r" 2>&1 | grep -E 'sync|rename|took|rror' || rc=$?
    echo "RESULT $err: pipeline rc=$rc, edit visible: $(git -C "$mnt/r" config gitbutler.target || echo no)"
    umount "$mnt"
done
