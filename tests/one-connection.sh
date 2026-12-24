#!/bin/bash
# tests/one-connection.sh — one run of send-to-nas (and of the rollback) must
# authenticate to the NAS exactly once: with a key agent that asks for every
# use (1Password with approvals not remembered), each new ssh connection is one
# more approval prompt.
#
# Runs a throw-away sshd on 127.0.0.1 as the current user, with its own host
# key and client key, so nothing touches ~/.ssh, an agent, or a real NAS.
# macOS only (the engine is). Counts "Accepted publickey" lines in the sshd log.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W=$(mktemp -d /tmp/stn-test.XXXXXX)
cleanup(){ [ -f "$W/sshd.pid" ] && kill "$(cat "$W/sshd.pid")" 2>/dev/null; rm -rf "$W"; }
trap cleanup EXIT
fail=0
check(){ if [ "$2" = "$3" ]; then echo "ok   $1 ($2)"; else echo "FAIL $1: got $2, want $3"; fail=1; fi; }

PORT=$(( 20000 + RANDOM % 20000 ))
ssh-keygen -q -t ed25519 -N '' -f "$W/hostkey"
ssh-keygen -q -t ed25519 -N '' -f "$W/clientkey"
cp "$W/clientkey.pub" "$W/authorized_keys"; chmod 600 "$W/authorized_keys"

# Remote tar: the engine speaks GNU tar; map its flags onto bsdtar for this test.
mkdir -p "$W/shim"
cat > "$W/shim/tar" <<'SH'
#!/bin/bash
a=(); for x in "$@"; do case "$x" in --warning=*|--no-overwrite-dir) ;; *) a+=("$x");; esac; done
exec /usr/bin/tar "${a[@]}"
SH
chmod +x "$W/shim/tar"

cat > "$W/sshd_config" <<CFG
Port $PORT
ListenAddress 127.0.0.1
HostKey $W/hostkey
PidFile $W/sshd.pid
AuthorizedKeysFile $W/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
LogLevel VERBOSE
ForceCommand PATH="$W/shim:/usr/bin:/bin"; eval "\$SSH_ORIGINAL_COMMAND"
CFG
cat > "$W/ssh_config" <<CFG
Host nas
  HostName 127.0.0.1
  Port $PORT
  User $(id -un)
  IdentityFile $W/clientkey
  IdentitiesOnly yes
  IdentityAgent none
  StrictHostKeyChecking no
  UserKnownHostsFile /dev/null
CFG
/usr/sbin/sshd -f "$W/sshd_config" -E "$W/sshd.log" || { echo "FAIL could not start sshd"; exit 1; }
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$W/sshd.pid" ] && break; sleep 0.2; done
auths(){ grep -c 'Accepted publickey' "$W/sshd.log"; }

export SEND_TO_NAS_SSH_CONFIG="$W/ssh_config"
export SEND_TO_NAS_CONFIG="$W/stn.conf"
printf 'NAS=nas\nDRIVE_GUARD=auto\n' > "$W/stn.conf"   # guard + name probe both run
mkdir -p "$W/src/a/sub" "$W/src/b" "$W/dest"
echo one > "$W/src/a/f1"; echo two > "$W/src/a/sub/f2"; echo three > "$W/src/b/f3"; echo four > "$W/src/c.txt"

# 1. a batch of three items
SEND_TO_NAS_DEST="$W/dest" SEND_TO_NAS_INLINE=1 SEND_TO_NAS_KEEP=1 \
SEND_TO_NAS_EVENTS="$W/ev.jsonl" SEND_TO_NAS_MANIFEST="$W/mf" \
  "$ROOT/bin/send-to-nas" "$W/src/a" "$W/src/b" "$W/src/c.txt" > "$W/run.out" 2>&1
check "batch authenticates once" "$(auths)" 1
check "all items copied" "$(grep -c '"result":"copied"' "$W/ev.jsonl")" 3
bad=0; while IFS= read -r l; do printf '%s' "$l" | python3 -c 'import sys,json;json.load(sys.stdin)' 2>/dev/null || bad=$((bad+1)); done < "$W/ev.jsonl"
check "event lines are valid JSON" "$bad" 0
check "socket dir removed after the run" "$(ls -d /tmp/stn-ssh.* 2>/dev/null | xargs -n1 stat -f '%Su' 2>/dev/null | grep -c "$(id -un)" || true)" 0
check "no ssh master left running" "$(pgrep -f "ControlPath=/tmp/stn-ssh" | wc -l | tr -d ' ')" 0

# 2. rollback of that batch (dry run, then apply)
before=$(auths)
"$ROOT/bin/send-to-nas-rollback" "$W/mf" all > /dev/null 2>&1
"$ROOT/bin/send-to-nas-rollback" "$W/mf" all --apply > "$W/rb.out" 2>&1
check "each rollback authenticates once" "$(( $(auths) - before ))" 2
check "rollback removed the copies" "$(find "$W/dest" -type f | wc -l | tr -d ' ')" 0

# 3. the app's case: a socket dir handed in, opened by the picker, reused by run
#    and rollback, and left for the app to close
D=$(mktemp -d /tmp/stn-ssh.XXXXXX)
before=$(auths)
ssh -F "$W/ssh_config" -c aes256-gcm@openssh.com -o BatchMode=yes -o LogLevel=ERROR -o ControlMaster=auto \
    -o ControlPath="$D/cm" -o ControlPersist=300 nas 'ls -1p /' > /dev/null
SEND_TO_NAS_SSH_DIR="$D" SEND_TO_NAS_DEST="$W/dest" SEND_TO_NAS_KEEP=1 \
SEND_TO_NAS_EVENTS="$W/ev2.jsonl" SEND_TO_NAS_MANIFEST="$W/mf2" \
  "$ROOT/bin/send-to-nas" "$W/src/a" > /dev/null 2>&1
SEND_TO_NAS_SSH_DIR="$D" "$ROOT/bin/send-to-nas-rollback" "$W/mf2" all --apply > /dev/null 2>&1
check "picker + run + rollback authenticate once" "$(( $(auths) - before ))" 1
check "handed-in master left open for the app" "$(ssh -F "$W/ssh_config" -o ControlPath="$D/cm" -O check nas 2>&1 | grep -c 'Master running')" 1
ssh -F "$W/ssh_config" -o ControlPath="$D/cm" -O exit nas 2>/dev/null; rm -rf "$D"

# 4. Ctrl-C mid-run still closes the master
mkdir -p "$W/big"; for i in $(seq 1 40); do echo "$i" > "$W/big/f$i"; done
SEND_TO_NAS_DEST="$W/dest" SEND_TO_NAS_INLINE=1 SEND_TO_NAS_KEEP=1 \
  "$ROOT/bin/send-to-nas" "$W/big" "$W/src/a" "$W/src/b" > /dev/null 2>&1 &
pid=$!; sleep 1.0; pkill -INT -P "$pid" 2>/dev/null; kill -INT "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
sleep 0.5
check "no ssh master left after Ctrl-C" "$(pgrep -f "ControlPath=/tmp/stn-ssh" | wc -l | tr -d ' ')" 0

[ "$fail" -eq 0 ] && echo "all passed" || { echo "--- run output"; cat "$W/run.out"; echo "--- sshd log tail"; tail -20 "$W/sshd.log"; }
exit "$fail"
