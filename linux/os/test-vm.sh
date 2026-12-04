#!/usr/bin/env bash
# Boots a Camera Bridge OS image in QEMU (UEFI) and checks it. Runs on a Linux host (KVM) and on macOS (Homebrew QEMU;
# arm64 images are hardware accelerated with HVF on Apple Silicon, amd64 images run under slow emulation).
# Everything happens in files under --work; no real disk is ever touched.
#
#   linux/os/test-vm.sh --image camera-bridge-os-0.1-arm64.img.xz [--arch arm64|amd64] [--tests LIST] [--keep]
#
#   --image FILE       the .img or .img.xz from build.sh
#   --arch A           arm64 or amd64 (default: guessed from the file name)
#   --disk-size SIZE   size the virtual disk is grown to before the first boot (default 32G; tests the first-boot growth). The nvr tests
#                      need it: recording keeps 8 GiB free and the size cap is the partition minus 2 x 8 GiB, so a 16G disk holds nothing.
#   --cpus N           virtual CPUs (default 2). The nvr tests encode the demo camera's 1080p picture in software: give it 4 if the host has them.
#   --seed-files N     nvr-archive: recordings in the seeded archive (default 2000; the check of start-up time is the same with 50)
#   --burst-from W     nvr: where the 40 simultaneous requests come from: host, guest or auto (default). QEMU's user-mode port forwarding, the
#                      only way this script reaches the box, resets connections that arrive together on a macOS host (40 at once lose 12 to 16,
#                      two at once lose one). guest runs the burst inside the box over ssh, on its own loopback, with the box's python3, and
#                      leaves the burst out of conformance.mjs; host sends it from this computer. auto: guest on macOS, host elsewhere.
#   --tests LIST       comma separated subset of: boot,ssh-off,system,persist,rescue,daemon,nvr,nvr-archive,nvr-faults,requests,away,factory-reset,wifi,
#                      recording-drive,installer,install-boot,update (default: all but update). update needs --update-dir. daemon and the three nvr tests
#                      need an image with the real camerabridged (they are skipped for --stub-daemon), and so does away's check of the Settings card.
#                      nvr, nvr-archive and nvr-faults are documented in docs/linux/BUILDING.md; their web client is linux/os/test-nvr.py.
#   --update-dir DIR   release files (SHA256SUMS, SHA256SUMS.sig, cb-os_*) of a NEWER version, built with the same --pubkey as the
#                      image; served from a fake "GitHub API" on the host. See docs/linux/BUILDING.md ("Testing updates").
#   --broken-dir DIR   (optional, with the update test) release files of a still newer version whose daemon never starts:
#                      the box must fall back to the previous version by itself after three failed boots
#   --boot-timeout S   seconds to wait for the web UI after power-on (default 300 accelerated, 1800 emulated)
#   --work DIR         scratch folder (default: a new temporary folder; deleted unless --keep)
#   --keep             keep the scratch folder (disks, logs)
#   --leave-running    for debugging: after the selected tests leave the VM running and print the ssh command (stop it with kill)
#
# The VM gets an SSH key through a systemd credential (SMBIOS / fw_cfg), which the image turns into "SSH enabled".
# Every boot also gets the credential cb.test.website: the address of a stand-in for the Camera Bridge website that this script runs on this
# computer (127.0.0.1:18091, which the VM reaches as 10.0.2.2; start_website). The box's secure address and Away from home call it instead of
# www.camera-bridge.app, and its certificate job asks the stand-in's ACME directory, which gives no certificate, instead of Let's Encrypt. A test
# VM never registers at the real website and never asks for a real certificate (images from before 2026-11-13 ignore the credential).
# Exit status 0 only if every selected test passed.
# shellcheck disable=SC2001,SC2012,SC2015,SC2016,SC2029,SC2054
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

image="" arch="" disk_size=32G cpus=2 seed_files=2000 burst_from=auto tests="" update_dir="" broken_dir="" boot_timeout="" work="" keep=0 leave=0
http_port=18080 ssh_port=12222 api_port=18090 website_port=18091
box_web_port=80   # the port the daemon listens on inside the box (http_port on the host is forwarded to it)
website_url="http://10.0.2.2:$website_port"   # the stand-in website as the box reaches it (QEMU's address for this computer)

while [ $# -gt 0 ]; do
    case $1 in
        --image) image=$2; shift ;;
        --arch) arch=$2; shift ;;
        --disk-size) disk_size=$2; shift ;;
        --cpus) cpus=$2; shift ;;
        --seed-files) seed_files=$2; shift ;;
        --burst-from) burst_from=$2; shift ;;
        --tests) tests=$2; shift ;;
        --update-dir) update_dir=$2; shift ;;
        --broken-dir) broken_dir=$2; shift ;;
        --boot-timeout) boot_timeout=$2; shift ;;
        --work) work=$2; shift ;;
        --keep) keep=1 ;;
        --leave-running) leave=1; keep=1 ;;
        -h|--help) sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

die() { echo "error: $*" >&2; exit 1; }
[ -n "$image" ] && [ -f "$image" ] || die "--image FILE is required"
if [ -z "$arch" ]; then
    case $image in *arm64*) arch=arm64 ;; *amd64*) arch=amd64 ;; *) die "cannot tell the architecture from the file name; use --arch" ;; esac
fi
[ -n "$tests" ] || tests="boot,ssh-off,system,persist,rescue,daemon,nvr,nvr-archive,nvr-faults,requests,away,factory-reset,wifi,recording-drive,installer,install-boot"
case $seed_files in ''|*[!0-9]*) die "--seed-files must be a number" ;; esac
case $cpus in ''|*[!0-9]*) die "--cpus must be a number" ;; esac
for tool in qemu-img curl ssh ssh-keygen python3; do command -v "$tool" >/dev/null || die "$tool is required"; done

host_os=$(uname -s)
host_arch=$(uname -m)
case $burst_from in
    auto) if [ "$host_os" = Darwin ]; then burst_from=guest; else burst_from=host; fi ;;
    host|guest) ;;
    *) die "--burst-from must be host, guest or auto" ;;
esac
case $arch in
    amd64) qemu="qemu-system-x86_64" ;;
    arm64) qemu="qemu-system-aarch64" ;;
    *) die "unknown architecture $arch" ;;
esac
command -v "$qemu" >/dev/null || die "$qemu is required"

# --- accelerator ----------------------------------------------------------------------------------------------------------
accel=tcg
if [ "$host_os" = Linux ] && [ -w /dev/kvm ]; then
    case "$arch:$host_arch" in amd64:x86_64|arm64:aarch64|arm64:arm64) accel=kvm ;; esac
elif [ "$host_os" = Darwin ] && [ "$arch" = arm64 ] && [ "$host_arch" = arm64 ]; then
    accel=hvf
fi
if [ -z "$boot_timeout" ]; then
    if [ "$accel" = tcg ]; then boot_timeout=1800; else boot_timeout=300; fi
fi
echo "QEMU: $qemu, accelerator: $accel, web UI wait limit: ${boot_timeout}s"

# --- firmware (UEFI) ------------------------------------------------------------------------------------------------------
fw_code="" fw_vars_template=""
find_first() { local f; for f in "$@"; do [ -f "$f" ] && { echo "$f"; return 0; }; done; return 1; }
if [ "$arch" = amd64 ]; then
    fw_code=$(find_first /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd /usr/share/edk2/x64/OVMF_CODE.4m.fd \
        /opt/homebrew/share/qemu/edk2-x86_64-code.fd /usr/local/share/qemu/edk2-x86_64-code.fd) || die "no x86-64 UEFI firmware (apt install ovmf)"
    fw_vars_template=$(find_first /usr/share/OVMF/OVMF_VARS_4M.fd /usr/share/OVMF/OVMF_VARS.fd /usr/share/edk2/x64/OVMF_VARS.4m.fd \
        /opt/homebrew/share/qemu/edk2-i386-vars.fd /usr/local/share/qemu/edk2-i386-vars.fd) || die "no UEFI variable store template"
else
    fw_code=$(find_first /usr/share/AAVMF/AAVMF_CODE.fd /usr/share/qemu-efi-aarch64/QEMU_EFI.fd \
        /opt/homebrew/share/qemu/edk2-aarch64-code.fd /usr/local/share/qemu/edk2-aarch64-code.fd) || die "no arm64 UEFI firmware (apt install qemu-efi-aarch64)"
    fw_vars_template=$(find_first /usr/share/AAVMF/AAVMF_VARS.fd /opt/homebrew/share/qemu/edk2-arm-vars.fd /usr/local/share/qemu/edk2-arm-vars.fd) \
        || fw_vars_template=""
fi

# --- scratch space --------------------------------------------------------------------------------------------------------
if [ -z "$work" ]; then work=$(mktemp -d "${TMPDIR:-/tmp}/cb-os-vm.XXXXXX"); fi
mkdir -p "$work"
work=$(cd "$work" && pwd)
# Only ever remove files this script itself creates (the folder may have been given by the user).
rm -f "$work"/disk.raw "$work"/target.raw "$work"/vars.fd "$work"/id_ed25519 "$work"/id_ed25519.pub "$work"/cred.txt \
    "$work"/serial.log "$work"/qemu.log "$work"/status.json "$work"/website.py "$work"/website.log
rm -rf "$work"/nvr
qemu_pid=""
api_pid=""
website_pid=""
ctl_path="/tmp/cbvm-$$.ctl"   # kept short: unix socket paths are limited to ~100 characters
kill_qemu_pidfile() {
    # the pid file is the authority: qemu_pid can be stale after a failed restart
    local p
    p=$(cat "$work/qemu.pid" 2>/dev/null || true)
    [ -z "$p" ] || kill "$p" 2>/dev/null || true
}
cleanup() {
    if [ "$leave" -eq 1 ] && [ -n "$qemu_pid" ]; then
        echo "VM left running (pid $qemu_pid). Log in with:"
        echo "  ssh -i $work/id_ed25519 -p $ssh_port -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@127.0.0.1"
        echo "Stop it with: kill $qemu_pid"
        return
    fi
    ssh -O exit -o "ControlPath=$ctl_path" root@127.0.0.1 2>/dev/null || true
    rm -f "$ctl_path"
    [ -z "$qemu_pid" ] || kill "$qemu_pid" 2>/dev/null || true
    kill_qemu_pidfile
    [ -z "$api_pid" ] || kill "$api_pid" 2>/dev/null || true
    [ -z "$website_pid" ] || kill "$website_pid" 2>/dev/null || true
    if [ "$keep" -eq 0 ]; then rm -rf "$work"; else echo "kept: $work"; fi
}
trap cleanup EXIT

# A VM left over from an earlier run would answer on our forwarded ports and make every result meaningless.
if curl -s --max-time 2 -o /dev/null "http://127.0.0.1:$http_port/"; then die "something already answers on port $http_port (a leftover VM? stop it first)"; fi
if (exec 3<>"/dev/tcp/127.0.0.1/$ssh_port") 2>/dev/null; then die "something already listens on port $ssh_port (a leftover VM? stop it first)"; fi
if (exec 3<>"/dev/tcp/127.0.0.1/$website_port") 2>/dev/null; then die "something already listens on port $website_port (a leftover stand-in website? stop it first)"; fi

echo "==> preparing the disk ($disk_size)"
case $image in
    *.xz) xz -dc "$image" >"$work/disk.raw" ;;
    *) cp "$image" "$work/disk.raw" ;;
esac
qemu-img resize -f raw "$work/disk.raw" "$disk_size" >/dev/null
ssh-keygen -q -t ed25519 -N '' -C cb-os-test -f "$work/id_ed25519"
cp "$work/id_ed25519.pub" "$work/cred.txt"

# --- running the VM -------------------------------------------------------------------------------------------------------
pass=0 failed=0
ok() { echo "  ok    $*"; pass=$((pass + 1)); }
no() { echo "  FAIL  $*"; failed=$((failed + 1)); }

fresh_vars() {
    if [ -n "$fw_vars_template" ]; then cp "$fw_vars_template" "$work/vars.fd"; else dd if=/dev/zero of="$work/vars.fd" bs=1m count=64 2>/dev/null || dd if=/dev/zero of="$work/vars.fd" bs=1M count=64 2>/dev/null; fi
}

# start_vm SSH(yes|no) DISK...   (disks are raw files; the first is the boot disk). Every boot gets the credential cb.test.website (the stand-in
# website, start_website); yes adds the SSH key's credential.
start_vm() {
    local ssh_key=$1; shift
    local args=() i=0 d
    case $arch in
        amd64) args+=(-machine "q35,accel=$accel" -cpu max) ;;
        arm64) if [ "$accel" = tcg ]; then args+=(-machine virt -cpu max); else args+=(-machine "virt,accel=$accel" -cpu host); fi ;;
    esac
    args+=(-smp "$cpus" -m 2048 -display none -serial "file:$work/serial.log")
    args+=(-drive "if=pflash,format=raw,unit=0,file=$fw_code,readonly=on")
    args+=(-drive "if=pflash,format=raw,unit=1,file=$work/vars.fd")
    for d in "$@"; do
        args+=(-drive "file=$d,if=none,id=disk$i,format=raw,cache=unsafe" -device "virtio-blk-pci,drive=disk$i,serial=cbtest$i,bootindex=$((i + 1))")
        i=$((i + 1))
    done
    args+=(-netdev "user,id=net0,hostfwd=tcp:127.0.0.1:$http_port-:80,hostfwd=tcp:127.0.0.1:$ssh_port-:22" -device virtio-net-pci,netdev=net0)
    args+=(-device virtio-rng-pci)
    # Both ways a VM hands systemd a credential, as for the SSH key: SMBIOS type 11 strings (one -smbios type=11 option holds them all) and fw_cfg.
    local smbios="type=11,value=io.systemd.credential:cb.test.website=$website_url"
    args+=(-fw_cfg "name=opt/io.systemd.credentials/cb.test.website,string=$website_url")
    if [ "$ssh_key" = yes ]; then
        smbios+=",value=io.systemd.credential:cb.ssh.authorized_keys=$(cat "$work/id_ed25519.pub")"
        args+=(-fw_cfg "name=opt/io.systemd.credentials/cb.ssh.authorized_keys,file=$work/cred.txt")
    fi
    args+=(-smbios "$smbios")
    : >"$work/serial.log"
    rm -f "$work/qemu.pid"
    "$qemu" "${args[@]}" -pidfile "$work/qemu.pid" >"$work/qemu.log" 2>&1 &
    qemu_pid=$!
}

stop_vm() {
    # Ask politely over SSH when possible, otherwise just cut the power (the data partition is journaled).
    if [ -n "$qemu_pid" ] && kill -0 "$qemu_pid" 2>/dev/null; then
        ssh_run 'systemctl poweroff' >/dev/null 2>&1 || true
        drop_ssh_master
        local n
        for ((n = 0; n < 30; n++)); do kill -0 "$qemu_pid" 2>/dev/null || break; sleep 1; done
        kill "$qemu_pid" 2>/dev/null || true
        wait "$qemu_pid" 2>/dev/null || true
    fi
    kill_qemu_pidfile
    qemu_pid=""
}

ssh_opts() {
    # One multiplexed connection: the firewall rate-limits new SSH connections (and a test makes hundreds of calls). ServerAlive: a master
    # whose VM went away (a reboot does not close its TCP connection through QEMU's user network) gives up within 15 s instead of
    # holding every later call (CI, 2026-10-16: "ssh did not come back after the reset").
    printf '%s\n' -o ControlMaster=auto -o "ControlPath=$ctl_path" -o ControlPersist=120 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o IdentitiesOnly=yes -o ConnectTimeout=5 \
        -o LogLevel=ERROR -o BatchMode=yes -i "$work/id_ed25519" -p "$ssh_port"
}
# drop_ssh_master: ends the multiplexed connection after the VM reboots or loses power (removing only its socket would leave the old
# master running, and a later call could still reach it).
drop_ssh_master() {
    ssh -O exit -o "ControlPath=$ctl_path" root@127.0.0.1 >/dev/null 2>&1 || true
    rm -f "$ctl_path"
}

ssh_run() {
    local opts=()
    while IFS= read -r o; do opts+=("$o"); done < <(ssh_opts)
    ssh "${opts[@]}" root@127.0.0.1 "$@"
}

# ssh_has COMMAND PATTERN: runs COMMAND on the VM, succeeds if its output matches PATTERN (grep -E). Captures the output
# first: "ssh | grep -q" would kill ssh with SIGPIPE and fail under pipefail.
ssh_has() {
    local out
    out=$(ssh_run "$1" 2>&1) || true
    grep -Eq -- "$2" <<<"$out"
}

wait_http() {
    # wait_http SECONDS: polls the status endpoint every 3 s; returns 0 when it answers.
    local n max=$(($1 / 3))
    for ((n = 0; n < max; n++)); do
        if curl -fsS --max-time 4 "http://127.0.0.1:$http_port/api/v1/status" >"$work/status.json" 2>/dev/null; then return 0; fi
        kill -0 "$qemu_pid" 2>/dev/null || { echo "  (QEMU exited)"; return 1; }
        sleep 3
    done
    return 1
}

wait_ssh() {
    local n
    for ((n = 0; n < 40; n++)); do
        if [ "$(ssh_run 'echo up' 2>/dev/null)" = "up" ]; then return 0; fi
        sleep 3
    done
    return 1
}

dump_serial() { echo "  --- last serial output ---"; tail -40 "$work/serial.log" | sed 's/^/  | /'; }

# --- the stand-in website -------------------------------------------------------------------------------------------------------
# start_website: a stand-in for the Camera Bridge website on 127.0.0.1:$website_port, which every box this script boots is told to call instead
# of the real one (start_vm: the credential cb.test.website). It answers the box API as the real website does (CameraBridge-web, src/lib/box):
# register hands out the names vmtest1, vmtest2, ... under box.camera-bridge.app, and address, acme and away take any call that carries the three
# signature headers of a name it handed out; signatures are not checked (the Swift tests and test-tls.sh check them). Its ACME directory, which
# lego asks in place of Let's Encrypt's, answers 503: no certificate is ever made. Every call is a line of JSON in $work/website.log: method,
# path, the name and timestamp headers, the signature's length (never the signature), the body (a public key or an address), the status and the
# answer.
start_website() {
    cat >"$work/website.py" <<'PY'
import http.server, json, sys, threading, time
LOG, PORT = sys.argv[1], int(sys.argv[2])
BOX = ".box.camera-bridge.app"
lock = threading.Lock()
names, labels = {}, {}   # public key -> name, name -> away label

def route(method, path, name, stamp, signature, body):
    if path == "/health":
        return 200, {"ok": True}
    if path.startswith("/acme/"):
        return 503, {"type": "urn:ietf:params:acme:error:serverInternal", "status": 503, "detail": "a test VM's stand-in for the website gives no certificates"}
    if not path.startswith("/api/v1/box/"):
        return 404, {"error": "Not found."}
    endpoint = path[len("/api/v1/box/"):]
    if (method, endpoint) == ("POST", "register"):
        key = body.get("publicKey") if isinstance(body, dict) else None
        if not isinstance(key, str) or not key:
            return 400, {"error": "A public key is required."}
        if key in names:
            return 200, {"name": names[key], "host": names[key] + BOX}
        names[key] = "vmtest%d" % (len(names) + 1)
        return 201, {"name": names[key], "host": names[key] + BOX}
    if not (name and stamp and stamp.isdigit() and signature):
        return 401, {"error": "Missing or malformed X-CB-Name, X-CB-Timestamp or X-CB-Signature."}
    if name not in names.values():
        return 401, {"error": "Signature not accepted."}
    if (method, endpoint) == ("POST", "address"):
        return 200, {"host": name + BOX, "type": "A", "ip": body.get("ip") if isinstance(body, dict) else None}
    if endpoint == "acme" and method in ("POST", "DELETE"):
        return 200, {"ok": True}
    if (method, endpoint) == ("POST", "away"):
        labels.setdefault(name, "vmtestaway%010d" % (len(labels) + 1))
        return 200, {"name": labels[name] + ".away.camera-bridge.app"}
    if (method, endpoint) == ("DELETE", "away"):
        return 200, {"ok": True}
    return 404, {"error": "Not found."}

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def handle_any(self):
        path = self.path.split("?")[0]
        size = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(size) if size > 0 else b""
        try:
            body = json.loads(raw) if raw else None
        except ValueError:
            body = raw.decode("utf-8", "replace")
        name, stamp, signature = (self.headers.get(h) for h in ("X-CB-Name", "X-CB-Timestamp", "X-CB-Signature"))
        with lock:
            code, answer = route(self.command, path, name, stamp, signature, body)
            with open(LOG, "a") as log:
                log.write(json.dumps({"at": round(time.time(), 3), "method": self.command, "path": path, "name": name, "timestamp": stamp,
                                      "signatureLength": len(signature or ""), "body": body, "status": code, "answer": answer}) + "\n")
        data = json.dumps(answer).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/problem+json" if path.startswith("/acme/") else "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_POST = do_DELETE = do_PUT = do_PATCH = handle_any

http.server.ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
PY
    : >"$work/website.log"
    python3 -I "$work/website.py" "$work/website.log" "$website_port" >"$work/website.err" 2>&1 &
    website_pid=$!
    local n
    for ((n = 0; n < 50; n++)); do
        if curl -fsS --max-time 2 -o /dev/null "http://127.0.0.1:$website_port/health" 2>/dev/null; then return 0; fi
        kill -0 "$website_pid" 2>/dev/null || break
        sleep 0.2
    done
    cat "$work/website.err" >&2 2>/dev/null || true
    return 1
}

# website_checks: the stand-in website from the daemon's side (start_website), in the daemon test: only the real daemon calls the website. On its
# first boot the box registered with the stand-in and told it its address; here the page's "Try again" asks for a certificate at once, which the
# tls-obtain job asks of the stand-in's ACME directory (lego) and does not get. The stand-in's log shows the calls, the box's files what it made
# of the answers.
website_checks() {
    local out ipv4 before n
    ssh_has 'journalctl -b -u camerabridged --no-pager -o cat' "a test VM: the secure address and Away from home call the stand-in website ${website_url//./\\.}, never www\\.camera-bridge\\.app" \
        && ok "the daemon took the credential cb.test.website: it calls the stand-in website $website_url, never www.camera-bridge.app" \
        || no "the daemon does not name the stand-in website: the credential cb.test.website did not reach it"
    ipv4=$(ssh_run "ip -4 -o addr show scope global | awk '{split(\$4, a, \"/\"); print a[1]; exit}'" 2>/dev/null || true)
    cat >"$work/website-client.py" <<'PY'
import http.cookiejar, json, sys, urllib.error, urllib.request
port, password = sys.argv[1], sys.argv[2]
base = "http://127.0.0.1:%s" % port
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
csrf = ""
def call(method, path, body=None):
    headers = {"Origin": base, "X-CSRF-Token": csrf}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    try:
        with opener.open(urllib.request.Request(base + path, data=data, headers=headers, method=method), timeout=100) as r:
            code, raw = r.status, r.read()
    except urllib.error.HTTPError as e:
        code, raw = e.code, e.read()
    try:
        return code, json.loads(raw or b"{}")
    except ValueError:
        return code, {}
code, info = call("GET", "/api/v1/session")
how = "setup" if info.get("setupRequired") else "login"
code, answer = call("POST", "/api/v1/auth/" + how, {"password": password})
csrf = answer.get("csrfToken", "")
print("signin", how, code)
def show(label, code, report):
    print(label, code, report.get("available"), report.get("enabled"), report.get("host") or "-", report.get("address") or "-")
show("report", *call("GET", "/api/v1/system/secure-address"))
show("retry", *call("POST", "/api/v1/system/secure-address/retry", {}))
PY
    ensure_admin_pw   # the same password as the daemon test's own client and the nvr tests
    before=$(website_count GET /acme/directory)
    out=$(python3 -I "$work/website-client.py" "$http_port" "$admin_pw" 2>&1 || true)
    echo "$out" | sed 's/^/        /'
    grep -Eq '^signin (setup 201|login 200)$' <<<"$out" || { no "the page's client could not sign in: $(grep '^signin' <<<"$out" || echo "$out" | tail -n 1)"; return; }
    grep -Eq "^report 200 True True vmtest[0-9]+\\.box\\.camera-bridge\\.app ${ipv4//./\\.}$" <<<"$out" \
        && ok "the page's secure address: on, with the name the stand-in gave (vmtest…) and the box's address $ipv4" \
        || no "the page's secure address is not the stand-in's name and the box's address $ipv4: $(grep '^report' <<<"$out" || true)"
    grep -q '^retry 200 ' <<<"$out" && ok "the page's Try again was answered" || no "the page's Try again was not answered: $(grep '^retry' <<<"$out" || true)"
    for ((n = 0; n < 30; n++)); do
        [ "$(website_count GET /acme/directory)" -gt "$before" ] && break
        sleep 2
    done
    [ "$(website_count GET /acme/directory)" -gt "$before" ] && ok "the certificate job asked the stand-in's ACME directory (lego), not Let's Encrypt" \
        || no "after Try again, no certificate job asked the stand-in's ACME directory within 60 s"
    for ((n = 0; n < 15; n++)); do ssh_has 'jq -r .state /run/camera-bridge/status/tls.json' '^failed$' && break; sleep 2; done
    out=$(ssh_run 'jq -c "[.state, .host]" /run/camera-bridge/status/tls.json; ls -A /srv/system/tls 2>/dev/null | grep -Ec "^(host|fullchain\.pem|privkey\.pem)$"; journalctl --merge -t cb-tls --no-pager -o cat' 2>&1 || true)
    [ "$(sed -n 1p <<<"$out")" = '["failed",null]' ] && [ "$(sed -n 2p <<<"$out")" = 0 ] && ok "no certificate: tls.json says failed, and the TLS front has no certificate, key or name" \
        || no "the box's certificate is not as a test box's should be: $(head -n 2 <<<"$out" | tr '\n' ' ')"
    grep -q "a test VM: certificates are asked of the stand-in website $website_url, never of Let's Encrypt" <<<"$out" && ! grep -q 'letsencrypt\.org' <<<"$out" \
        && ok "cb-tls took the credential too, and Let's Encrypt's address is nowhere in its log" || no "cb-tls did not use the stand-in, or its log names letsencrypt.org"
    # lego keeps an account folder per ACME server it ever spoke to (named after the server's host and port), kept across boots until a factory
    # reset: every certificate try of this box since its first boot, the ones before this test's Try again included.
    out=$(ssh_run 'ls /srv/system/tls/lego/accounts 2>&1 | paste -sd " " -' 2>&1 || true)
    [ "$out" = "10.0.2.2_$website_port" ] && ok "lego has an account with the stand-in alone ($out): no try of this box ever reached Let's Encrypt" \
        || no "lego's accounts on the box: $out (only 10.0.2.2_$website_port, the stand-in, is allowed)"
    # What the stand-in was asked, in order: register first (a public key), then the box's address signed with the name it was given, every signed
    # call's timestamp above the one before, and every answer a success but the ACME directory's.
    out=$(python3 -I - "$work/website.log" "$ipv4" <<'PY'
import json, re, sys
calls = []
for line in open(sys.argv[1]):
    try:
        calls.append(json.loads(line)) if line.endswith("\n") else None   # a line still being written is left for the next look
    except ValueError:
        pass
ipv4 = sys.argv[2]
box = [c for c in calls if c["path"].startswith("/api/v1/box/")]
def fail(why):
    print(why)
    sys.exit()
if not box or (box[0]["method"], box[0]["path"]) != ("POST", "/api/v1/box/register"):
    fail("the first call was not POST register: %s" % [(c["method"], c["path"]) for c in box[:3]])
first = box[0]
if not re.fullmatch(r"[A-Za-z0-9+/]{43}=", str((first.get("body") or {}).get("publicKey"))):
    fail("register did not send a 32-byte public key in base64: %s" % first.get("body"))
name = (first.get("answer") or {}).get("name")
if first["status"] != 201 or not name:
    fail("register was answered %s %s" % (first["status"], first.get("answer")))
sent = [c for c in box if c["method"] == "POST" and c["path"] == "/api/v1/box/address" and c["name"] == name]
if not sent:
    fail("the box never sent its address signed as %s" % name)
if (sent[0].get("body") or {}).get("ip") != ipv4 or sent[0]["signatureLength"] != 88 or not (sent[0]["timestamp"] or "").isdigit():
    fail("the address call: ip %s, signature of %s characters, timestamp %s" % ((sent[0].get("body") or {}).get("ip"), sent[0]["signatureLength"], sent[0]["timestamp"]))
last = {}
for c in box:
    if c["name"]:
        stamp = int(c["timestamp"] or 0)
        if stamp <= last.get(c["name"], 0):
            fail("a signed call's timestamp did not rise: %s %s" % (c["method"], c["path"]))
        last[c["name"]] = stamp
bad = [(c["method"], c["path"], c["status"]) for c in calls if c["path"] != "/health" and not c["path"].startswith("/acme/") and not 200 <= c["status"] < 300]
if bad:
    fail("calls the stand-in refused: %s" % bad)
print("yes %s %d" % (name, len(box)))
PY
)
    case $out in
        "yes "*) read -r _ n before <<<"$out"
                 ok "the stand-in's log: register with a public key ($n), then the address $ipv4 signed as $n, timestamps rising, and a success for each of the box's $before calls" ;;
        *) no "the box's calls to the stand-in website: $out" ;;
    esac
    out=$(ssh_run 'jq -c "[.name, .host, .address]" /var/lib/camera-bridge/secure-address.json' 2>&1 || true)
    [[ $out =~ ^\[\"(vmtest[0-9]+)\",\"vmtest[0-9]+\.box\.camera-bridge\.app\",\"([0-9.]+)\"\]$ ]] && [ "${BASH_REMATCH[2]}" = "$ipv4" ] \
        && [ "$out" = "[\"${BASH_REMATCH[1]}\",\"${BASH_REMATCH[1]}.box.camera-bridge.app\",\"$ipv4\"]" ] \
        && ok "the box keeps the stand-in's name and host and the address it sent (secure-address.json)" || no "secure-address.json holds: $out"
}

# website_count METHOD PATH: how many such calls the stand-in website has logged.
website_count() {
    python3 -I - "$work/website.log" "$1" "$2" <<'PY'
import json, sys
n = 0
for line in open(sys.argv[1]):
    try:
        call = json.loads(line) if line.endswith("\n") else {}   # a line still being written is left for the next look
    except ValueError:
        call = {}
    n += call.get("method") == sys.argv[2] and call.get("path") == sys.argv[3]
print(n)
PY
}

# ssh_why: when SSH does not answer, says which part is missing. QEMU's port forward always accepts, then: a banner means sshd runs (so it
# is the key), a quick close means nothing listens on 22 (sshd did not start), and silence means the firewall drops it (port 22 not open).
ssh_why() {
    local start banner
    start=$(date +%s)
    banner=$(timeout 8 bash -c "exec 3<>/dev/tcp/127.0.0.1/$ssh_port && head -c 32 <&3" 2>/dev/null | tr -d '\r\n' || true)
    if [ -n "$banner" ]; then echo "  (sshd answers \"$banner\": the key was not accepted)"
    elif [ $(($(date +%s) - start)) -lt 6 ]; then echo "  (nothing listens on port 22: sshd did not start)"
    else echo "  (no answer on port 22: the firewall drops it, so port 22 was not opened)"; fi
}

selected() { case ",$tests," in *",$1,"*) return 0 ;; esac; return 1; }

# --- helpers of the nvr tests (their web client is test-nvr.py; docs/linux/BUILDING.md describes the tests) ---------------------
nvr_dir="$work/nvr" nvr_ready=0 admin_pw=""
# nvr-archive: find(1) tests that leave out the days of its expired recordings, which a box that does not know its clock is right keeps and
# deletes as soon as it does (at any time, also during a later test); and whether aging itself went untested (said at the end).
not_expired="" aging_untested=0
rec=/var/lib/camera-bridge/recordings

ensure_admin_pw() { [ -n "$admin_pw" ] || admin_pw=$(openssl rand -hex 16); }

is_stub_daemon() { ssh_has 'test -e /usr/bin/camerabridged && grep -q "^#!/usr/bin/python3" /usr/bin/camerabridged && echo stub' '^stub$'; }

# nvr_phase PHASE [ARGS...]: runs one phase of test-nvr.py against the forwarded web port; its "ok  " and "FAIL " lines become results here.
nvr_phase() {
    local line before=$failed
    ensure_admin_pw
    mkdir -p "$nvr_dir"
    rm -f "$nvr_dir/rc"
    while IFS= read -r line; do
        case $line in
            "ok  "*) ok "${line#ok  }" ;;
            "FAIL "*) no "${line#FAIL }" ;;
            *) echo "        $line" ;;
        esac
    done < <(CB_TEST_PASSWORD="$admin_pw" python3 -I "$HERE/test-nvr.py" "$@" --base "http://127.0.0.1:$http_port" --dir "$nvr_dir" 2>&1; echo "$?" >"$nvr_dir/rc")
    [ "$(cat "$nvr_dir/rc" 2>/dev/null || echo 1)" -eq 0 ] || [ "$failed" -gt "$before" ] || no "test-nvr.py $1 failed without saying why (see the lines above)"
}

# nvr_state KEY: a value test-nvr.py keeps between phases (the camera's id).
nvr_state() { python3 -I "$HERE/test-nvr.py" state --key "$1" --dir "$nvr_dir"; }

# nvr_burst: the 40 simultaneous requests (phase burst). The only way this script reaches the box is QEMU's user-mode port forwarding, and on a
# macOS host that resets connections which arrive together (measured on the arm64 image: 40 health requests at once lose 12 to 16, two at once
# lose one, 300 one after the other lose none). With --burst-from guest (the default on macOS) the same test-nvr.py therefore runs inside the box,
# on the box's own loopback, with the box's python3 (/usr/bin/python3 is there: Debian's systemd-ukify depends on it), and what it prints is
# read as for any phase. With --burst-from host (the default elsewhere) the phase runs here, as it always did. The session (cookie and CSRF token
# of this run's throw-away box) is copied into the box's /tmp for the length of the phase and removed again.
nvr_burst() {
    if [ "${burst_from:-host}" = host ]; then nvr_phase burst; return; fi
    local line rc=1 before=$failed
    echo "        (the burst runs inside the box: QEMU's user-mode port forwarding resets connections that arrive together on this host)"
    if ! ssh_has 'command -v python3 >/dev/null && echo yes' '^yes$'; then
        no "the burst cannot run inside the box: it has no python3 (--burst-from host sends it from this computer instead)"
        return
    fi
    rm -rf "$nvr_dir/inside"
    mkdir -p "$nvr_dir/inside"
    cp "$HERE/test-nvr.py" "$nvr_dir/inside/test-nvr.py"
    cp "$nvr_dir/state.json" "$nvr_dir/inside/state.json"
    if ! tar --format=ustar -C "$nvr_dir/inside" -cf - test-nvr.py state.json | ssh_run 'rm -rf /tmp/nvr-inside; mkdir -m 700 /tmp/nvr-inside && tar -C /tmp/nvr-inside -xf -'; then
        rm -rf "$nvr_dir/inside"
        no "the burst cannot run inside the box: test-nvr.py could not be copied there"
        return
    fi
    rm -rf "$nvr_dir/inside"
    while IFS= read -r line; do
        case $line in
            "ok  "*) ok "${line#ok  }" ;;
            "FAIL "*) no "${line#FAIL }" ;;
            "rc="[0-9]*) rc=${line#rc=} ;;
            *) echo "        $line" ;;
        esac
    done < <(ssh_run "cd /tmp/nvr-inside && python3 -I test-nvr.py burst --base http://127.0.0.1:${box_web_port:-80} --dir /tmp/nvr-inside --inside-box 2>&1; echo rc=\$?")
    ssh_run 'rm -rf /tmp/nvr-inside' || true
    [ "$rc" -eq 0 ] || [ "$failed" -gt "$before" ] || no "test-nvr.py burst (inside the box) failed without saying why (see the lines above)"
}

# nvr_setup: sign in, add the demo camera, choose the folder, switch Record on and wait for 20 s of video. Once per run.
nvr_setup() {
    [ "$nvr_ready" -eq 0 ] || return 0
    nvr_ready=1
    nvr_phase session
    nvr_phase add-camera
    nvr_phase folder-required
    nvr_phase choose-folder
    nvr_phase record-on --seconds 20
}

# nvr_decode FILE LABEL: the box's own ffmpeg decodes what the API served (init segment + fragments, as the browser would append them).
nvr_decode() {
    local out streams frames before=$failed
    ssh_run 'cat >/tmp/nvr-served.mp4' <"$1"
    out=$(ssh_run 'ffmpeg -v error -i /tmp/nvr-served.mp4 -f null - 2>&1; echo "status=$?"' || true)
    if [ "$out" = "status=0" ]; then ok "ffmpeg on the box decodes $2 without a message"; else no "ffmpeg on the box reported on $2: $(echo "$out" | head -3 | tr '\n' '|')"; fi
    streams=$(ssh_run "ffprobe -v error -show_entries stream=codec_name,codec_type -of csv=p=0 /tmp/nvr-served.mp4 2>/dev/null | tr ',' '\\n' | sort | tr '\\n' ' '" || true)
    if [ "$streams" = "h264 video " ]; then ok "$2 holds one stream: h264 video"; else no "$2 holds these streams: ${streams:-none}"; fi
    frames=$(ssh_run 'ffprobe -v error -count_frames -select_streams v:0 -show_entries stream=nb_read_frames -of csv=p=0 /tmp/nvr-served.mp4 2>/dev/null' || true)
    case $frames in ''|*[!0-9]*) no "$2: ffprobe counted \"$frames\" frames" ;; *) if [ "$frames" -ge 10 ]; then ok "$2 has $frames frames"; else no "$2 has only $frames frames"; fi ;; esac
    ssh_run 'rm -f /tmp/nvr-served.mp4' || true
    if [ "$failed" -gt "$before" ]; then mkdir -p "$nvr_dir/diag"; cp "$1" "$nvr_dir/diag/failed-$(basename "$1")"; fi   # test pattern video, no secret: kept for the owner of the muxer
}

# nvr_seconds ACTION: runs `systemctl ACTION camerabridged` on the box (Type=notify: it returns when the daemon said READY=1) and prints
# how many seconds that took.
nvr_seconds() {
    local started=$SECONDS
    ssh_run "systemctl $1 camerabridged" >/dev/null 2>&1 || true
    echo $((SECONDS - started))
}

# nvr_diag LABEL: what a person needs to understand a failed run without the VM (CI uploads the folder).
nvr_diag() {
    mkdir -p "$nvr_dir/diag"
    ssh_run 'journalctl -u camerabridged --no-pager -o short-iso | tail -n 500' >"$nvr_dir/diag/$1-journal.txt" 2>&1 || true
    ssh_run 'uptime; df -h /srv; free -m; systemctl status camerabridged --no-pager | head -n 20; ls -lR /var/lib/camera-bridge/recordings | head -n 150' >"$nvr_dir/diag/$1-box.txt" 2>&1 || true
}

# nvr_journal_lines: lines the daemon has logged in this boot.
nvr_journal_lines() { ssh_run 'journalctl -u camerabridged -b --no-pager -o cat | wc -l' | tr -d ' '; }

# nvr_ask_chrony: writes $nvr_dir/ask-chrony, which test-nvr.py runs when the box says its age rule runs although chrony was not seen
# synchronized: it asks the box's chrony once more (chronyc waitsync 1) and prints "synchronized" or "unsynchronized", then the box's uptime in
# seconds. (The same ssh options as ssh_run, so it shares the multiplexed connection, and works again after a reboot.)
nvr_ask_chrony() {
    local opts=() o
    while IFS= read -r o; do opts+=("$o"); done < <(ssh_opts)
    mkdir -p "$nvr_dir"
    {
        echo '#!/bin/bash'
        printf 'exec ssh'
        printf ' %q' "${opts[@]}" root@127.0.0.1 'if chronyc -n waitsync 1 >/dev/null 2>&1; then echo synchronized; else echo unsynchronized; fi; cut -d. -f1 /proc/uptime'
        echo
    } >"$nvr_dir/ask-chrony"
    chmod 0700 "$nvr_dir/ask-chrony"
}

# nvr_expired_files: how many files (.mp4 and .cbidx) of nvr-archive's expired recordings are on the box's disk.
nvr_expired_files() {
    ssh_run "find $rec/$CAM_DIR/$OLD_FOREIGN_DAY $rec/$CAM_DIR/$OLD_EMPTY_DAY -type f \\( -name '*.mp4' -o -name '*.cbidx' \\) 2>/dev/null | wc -l" | tr -d ' '
}

# --- the away test --------------------------------------------------------------------------------------------------------
# Away from home (docs/superpowers/specs/2026-11-12-away-from-home-design.md; linux/os/README.md, "Away from home"): cb-away keeps the WireGuard
# interface wg-away and UDP 51820 in the firewall's set away_port. The test sends the away-set job the way the daemon sends it, and a WireGuard
# peer in a network namespace inside the box (cbpeer, joined to the box by the veth pair cbv0/cbv1) plays a device away from home. The peer's
# outer address, 2001:db8:cb::2, is reached through a link-local gateway, and cb-lan-prefixes leaves routes through a gateway out of the local
# network, so the firewall treats that address like one on the internet.
away_status=/run/camera-bridge/status/away.json
away_job=/run/camera-bridge/status/away-set.json
away_keys=/run/cb-away-test               # the test peers' keys: root only, on the box's /run
away_box=10.123.45.1 away_peer_ip=10.123.45.2
away_a="" away_b="" away_box_key="" away_box_ipv4="" away_handshake=0 away_cert=0 away_tls_dir=0

# away_request JSON: the away-set request, written as the daemon writes it (as camerabridge, into its request folder), then up to 30 s for its
# job. Succeeds when status/away-set.json says ok. The status the request before left is removed first: its "ok" would otherwise be read as
# this request's before the job has even run.
away_request() {
    local n state=""
    ssh_run "rm -f $away_job" || return 1
    ssh_run "runuser -u camerabridge -- sh -c 'printf \"%s\\n\" \"\$1\" >/run/camera-bridge/requests/away-set.json' sh '$1'" || return 1
    for ((n = 0; n < 30; n++)); do
        state=$(ssh_run "jq -r .state $away_job 2>/dev/null" 2>/dev/null || true)
        case $state in ok) return 0 ;; failed) break ;; esac
        sleep 1
    done
    echo "        away-set: ${state:-no status}; away.json: $(ssh_run "jq -c '{state, message}' $away_status" 2>&1 || true)"
    return 1
}

# away_on KEY: the request that turns Away from home on with one device, KEY at the peer's address, in the subnet 10.123.45.0/24.
away_on() { printf '{"on": true, "port": 51820, "subnet": "10.123.45.0/24", "peers": [{"publicKey": "%s", "address": "%s"}]}' "$1" "$away_peer_ip"; }

# away_script: runs the bash script on stdin on the box, with the test's values in its environment: A and B (the peers' public keys), KEY (the
# box's), BOX and PEER (the tunnel addresses), IPV4 (the box's home address), KEYS (the folder of the peers' keys) and S (status/away.json).
# It prints what the script printed and never fails: each check compares that output with what it expects, so a box that could not be
# reached fails the check.
away_script() {
    ssh_run "export A='$away_a' B='$away_b' KEY='$away_box_key' BOX=$away_box PEER=$away_peer_ip IPV4='$away_box_ipv4' KEYS=$away_keys S=$away_status; bash -s" 2>&1 || true
}

# away_wait SECONDS COMMAND PATTERN: ssh_has, asked again every second until the output matches or the time is up.
away_wait() {
    local n
    for ((n = 0; n < $1; n++)); do ssh_has "$2" "$3" && return 0; sleep 1; done
    return 1
}

# away_ping: two pings from the peer to the box's tunnel address; succeeds when one is answered.
away_ping() { ssh_run "ip netns exec cbpeer ping -c 2 -W 2 $away_box" >/dev/null 2>&1; }

# away_peer_as a|b: the peer in cbpeer takes that test key and starts afresh. Its box peer is removed and added again, which drops the session
# it holds: after the box's interface was made again, a session from before would wait some 15 s before shaking hands anew.
away_peer_as() {
    ssh_run "ip netns exec cbpeer wg set wgpeer private-key $away_keys/$1.key peer '$away_box_key' remove && ip netns exec cbpeer wg set wgpeer peer '$away_box_key' endpoint '[2001:db8:cb::1]:51820' allowed-ips $away_box/32,$away_box_ipv4/32" >/dev/null 2>&1
}

# away_id UNIT: the unit's invocation id, which every start of a unit renews.
away_id() { ssh_run "systemctl show -p InvocationID --value $1" 2>/dev/null || true; }

# away_restarted UNIT ID: waits up to 15 s for UNIT to run under an invocation id other than ID, which only a new start gives it. A unit that a
# restart of the firewall reaches through PartOf= starts again after the firewall itself, so it may lag behind the command.
away_restarted() {
    local n id
    for ((n = 0; n < 15; n++)); do
        id=$(away_id "$1")
        [ -n "$2" ] && [ -n "$id" ] && [ "$id" != "$2" ] && return 0
        sleep 1
    done
    return 1
}

# away_reload_mark UNIT: the process id of UNIT's last ExecReload= run as systemd records it (0 before the first one).
away_reload_mark() { ssh_run "systemctl show -p ExecReload --value $1 | sed -n 's/.* pid=\\([0-9]*\\) .*/\\1/p'" 2>/dev/null || true; }

# away_reload_record UNIT: the pid, code and status of UNIT's last ExecReload= run, for a failure's message.
away_reload_record() { ssh_run "systemctl show -p ExecReload --value $1" 2>/dev/null | grep -oE 'pid=[0-9]+ ; code=[^ ]+ ; status=[^ ]+' | head -n 1 || true; }

# away_reloaded UNIT MARK: waits up to 15 s for UNIT's ExecReload= to have run since MARK (away_reload_mark) and to have ended, then says
# whether it ended well. systemd records the run's pid when it starts and its code (exited, killed or dumped) only when it ends. A reload that
# nftables.service passes on (ReloadPropagatedFrom=) starts only once the firewall's own reload has ended, which is when systemctl returns:
# camera-bridge-away.service's run may still be going (code=(null)) when its pid first shows.
away_reloaded() {
    local n record mark
    for ((n = 0; n < 15; n++)); do
        record=$(ssh_run "systemctl show -p ExecReload --value $1" 2>/dev/null || true)
        mark=$(sed -n 's/.* pid=\([0-9]*\) .*/\1/p' <<<"$record")
        if [ -n "$2" ] && [ -n "$mark" ] && [ "$mark" != 0 ] && [ "$mark" != "$2" ] && grep -Eq ' code=(exited|killed|dumped) ' <<<"$record"; then
            grep -Eq ' code=exited ; status=0[/ ]' <<<"$record"
            return
        fi
        sleep 1
    done
    return 1
}

# away_firewall ACTION UNIT...: runs systemctl ACTION UNIT... for the firewall, then restarts camera-bridge-ssh.service, which puts port 22 back
# for this script's new connections (that unit does not follow the firewall). Both run in a unit of their own (systemd-run), so they finish
# even if this SSH session were cut while the rules are loaded again. It fails as systemctl ACTION did (systemd-run --wait ends with the
# status of the unit's command), and then prints the firewall's last log lines.
away_firewall() {
    ssh_run "systemd-run --wait --quiet --collect -- sh -c 'systemctl $*; rc=\$?; systemctl restart camera-bridge-ssh.service; exit \$rc'" >/dev/null 2>&1 && return 0
    ssh_run 'journalctl -u nftables.service -n 5 --no-pager -o cat' 2>&1 | tr '\n' ' ' || true
    return 1
}

# away_curl URL: curl from the peer's namespace; prints curl's exit status (0: an answer; 7: refused; 28: no answer within 4 s).
away_curl() { ssh_run "ip netns exec cbpeer curl -skg -o /dev/null --max-time 4 '$1'; echo \$?" 2>/dev/null | tail -n 1 || true; }

# away_dropped WHAT URL CONTROL PATTERN: WHAT, asked from the peer (curl URL), gets no answer at all: curl times out (28), so the firewall
# dropped it, where a closed port would have refused it (7). That counts only when the box itself gets an answer from the same place (CONTROL,
# run on the box, where lo lets it in, matches PATTERN) and the tunnel answers a ping right after: a missing listener or a tunnel that went
# dead would time out too. Fails (after the result) when WHAT was not shown to be dropped.
away_dropped() {
    local rc
    rc=$(away_curl "$2")
    if [ "$rc" != 28 ]; then no "$1 was not dropped (curl exited ${rc:-without a status}; 28 is a time-out)"; return 1; fi
    if ! ssh_has "$3" "$4"; then no "$1 timed out, but the box itself gets no answer there either, so this proves nothing"; return 1; fi
    if ! away_ping; then no "$1 timed out, but the tunnel stopped answering pings, so this proves nothing"; return 1; fi
    ok "$1 is dropped: curl timed out after 4 s, while the box itself gets an answer there and the tunnel still answers pings"
}

# run_away_test: the tunnel from the root side, step by step (the plan's Task 10). A step that the later ones need ends the test when it fails.
run_away_test() {
    local out pub id_nft id_away mark_nft mark_away
    # Off by default: the boot unit ran and wrote the off status, and nothing is open.
    out=$(away_script <<'EOS'
state=$(systemctl is-active camera-bridge-away.service)
[ "$state" = active ] || { echo "camera-bridge-away.service is $state"; exit; }
jq -e '.state == "off" and .publicKey == null and .peers == []' "$S" >/dev/null 2>&1 || { echo "away.json: $(head -c 300 "$S" 2>&1)"; exit; }
if ip link show wg-away >/dev/null 2>&1; then echo "wg-away exists"; exit; fi
listing=$(nft list set inet camera_bridge away_port 2>&1) || { echo "no set away_port: $listing"; exit; }
if grep -q elements <<<"$listing"; then echo "away_port holds $(grep elements <<<"$listing")"; exit; fi
if systemctl is-active --quiet camera-bridge-away-status.timer; then echo "the status timer runs"; exit; fi
echo yes
EOS
)
    [ "$out" = yes ] && ok "Away from home is off by default: camera-bridge-away.service is active, away.json says off, no wg-away, an empty away_port, no status timer" \
        || no "Away from home is not off as on a fresh box: $out"

    # 1. The test peers' keys, made on the box as a device makes its own.
    out=$(away_script <<'EOS'
rm -rf "$KEYS" && install -d -m 0700 "$KEYS" && cd "$KEYS" || exit
umask 077
for k in a b; do wg genkey >"$k.key" && wg pubkey <"$k.key" >"$k.pub" || exit; done
cat a.pub b.pub
EOS
)
    away_a=$(sed -n 1p <<<"$out") away_b=$(sed -n 2p <<<"$out")
    if [[ $away_a =~ ^[A-Za-z0-9+/]{43}=$ && $away_b =~ ^[A-Za-z0-9+/]{43}=$ && $away_a != "$away_b" ]]; then
        ok "the test peers' keys A and B were made on the box (wg genkey and wg pubkey, umask 077, in $away_keys)"
    else
        no "the test peers' keys could not be made on the box: $out"; return
    fi
    # The box's home address: the peer routes it through the tunnel too, as a phone does with the address its secure name points at. It is
    # read from the box's own network interface (Ethernet or Wi-Fi), so it does not depend on a default route.
    away_box_ipv4=$(away_script <<'EOS'
ip -4 -o addr show scope global | awk '$2 ~ /^(en|eth|wl)/ {split($4, a, "/"); print a[1]; exit}'
EOS
)
    if ! [[ $away_box_ipv4 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then no "the box's home IPv4 address could not be read: $away_box_ipv4"; return; fi

    # 2. On with A at 10.123.45.2.
    if ! away_request "$(away_on "$away_a")"; then no "Away from home could not be turned on with A: the away-set job did not end ok"; return; fi
    ok "the away-set job turned Away from home on with A at $away_peer_ip (subnet 10.123.45.0/24)"
    away_box_key=$(ssh_run "jq -r .publicKey $away_status" 2>/dev/null || true)
    out=$(away_script <<'EOS'
mode=$(stat -c %a:%U:%G "$S" 2>&1)
[ "$mode" = 640:root:camerabridge ] || { echo "away.json is $mode"; exit; }
jq -e '.state == "ok" and .message == null and (.publicKey | test("^[A-Za-z0-9+/]{43}=$")) and .port == 51820 and any(.peers[]; .publicKey == env.A)' "$S" \
    >/dev/null 2>&1 || { echo "away.json: $(head -c 400 "$S" 2>&1)"; exit; }
[ "$KEY" = "$(wg show wg-away public-key 2>&1)" ] || { echo "its publicKey is not wg-away's"; exit; }
echo yes
EOS
)
    [ "$out" = yes ] && ok "away.json says ok, is 640 root:camerabridge, and holds wg-away's 44-character public key and device A" \
        || { no "away.json is not what turning on should write: $out"; return; }
    out=$(away_script <<'EOS'
link=$(ip -o link show dev wg-away 2>&1) || { echo "no wg-away: $link"; exit; }
grep -Eq '[<,]UP[,>]' <<<"$link" || { echo "wg-away is not up: $link"; exit; }
grep -q ' mtu 1280 ' <<<"$link" || { echo "wg-away's MTU is not 1280: $link"; exit; }
ip -o -4 addr show dev wg-away | grep -q " inet $BOX/24 " || { echo "wg-away's address: $(ip -o -4 addr show dev wg-away 2>&1)"; exit; }
[ "$(wg show wg-away listen-port 2>&1)" = 51820 ] || { echo "wg-away listens on $(wg show wg-away listen-port 2>&1)"; exit; }
echo yes
EOS
)
    [ "$out" = yes ] && ok "wg-away is up with $away_box/24, MTU 1280 and listen port 51820" || no "wg-away is not as it should be: $out"
    ssh_has 'nft list set inet camera_bridge away_port' 'elements = \{ 51820 \}' && ok "the firewall's set away_port holds 51820, and nothing else" \
        || no "away_port does not hold 51820 alone: $(ssh_run 'nft list set inet camera_bridge away_port' 2>&1 | tr '\n' ' ')"
    out=$(away_script <<'EOS'
mode=$(stat -c %a:%U /srv/system/away/private.key 2>&1)
[ "$mode" = 600:root ] || { echo "private.key is $mode"; exit; }
if runuser -u camerabridge -- cat /srv/system/away/private.key >/dev/null 2>&1; then echo "the daemon user can read private.key"; exit; fi
echo yes
EOS
)
    [ "$out" = yes ] && ok "/srv/system/away/private.key is 600 root, and the daemon user cannot read it" || no "the box's private key is not kept from the daemon user: $out"
    out=$(away_script <<'EOS'
f=/run/systemd/network/50-wg-away.netdev
mode=$(stat -c %a:%U:%G "$f" 2>&1)
[ "$mode" = 640:root:systemd-network ] || { echo "the netdev is $mode"; exit; }
if runuser -u camerabridge -- cat "$f" >/dev/null 2>&1; then echo "the daemon user can read the netdev, which holds the box's key"; exit; fi
echo yes
EOS
)
    [ "$out" = yes ] && ok "50-wg-away.netdev (it holds the key for networkd) is 640 root:systemd-network, and the daemon user cannot read it" \
        || no "networkd's file with the box's key is not as it should be: $out"
    away_wait 5 'systemctl is-active camera-bridge-away-status.timer' '^active$' && ok "camera-bridge-away-status.timer is active" \
        || no "camera-bridge-away-status.timer is not active"
    out=$(away_script <<'EOS'
k=$(cat /srv/system/away/private.key 2>/dev/null)
[ "${#k}" -eq 44 ] || { echo "private.key holds no key"; exit; }
found=$(grep -rlF -- "$k" /run/camera-bridge/status 2>/dev/null)
[ -z "$found" ] || { echo "the key is in $found"; exit; }
[ "$(journalctl -b --no-pager -o cat 2>/dev/null | grep -cF -- "$k")" = 0 ] || { echo "the key is in this boot's journal"; exit; }
echo yes
EOS
)
    [ "$out" = yes ] && ok "no file under /run/camera-bridge/status and no line of this boot's journal holds the box's private key" \
        || no "the box's private key leaked: $out"

    # 3. A peer in a network namespace. Its WireGuard interface is made inside the namespace, so its socket stays there and its packets take
    # the veth pair; each side reaches the other's /128 through the other's link-local address.
    out=$(away_script <<'EOS'
set -e
ip netns add cbpeer
ip link add cbv0 type veth peer name cbv1 netns cbpeer
ip addr add fe80::1/64 dev cbv0 nodad
ip addr add 2001:db8:cb::1/128 dev cbv0 nodad
ip link set cbv0 up
ip -n cbpeer link set lo up
ip -n cbpeer addr add fe80::2/64 dev cbv1 nodad
ip -n cbpeer addr add 2001:db8:cb::2/128 dev cbv1 nodad
ip -n cbpeer link set cbv1 up
ip route add 2001:db8:cb::2/128 via fe80::2 dev cbv0
ip -n cbpeer route add 2001:db8:cb::1/128 via fe80::1 dev cbv1
ip -n cbpeer link add wgpeer type wireguard
ip netns exec cbpeer wg set wgpeer private-key "$KEYS/a.key" peer "$KEY" endpoint '[2001:db8:cb::1]:51820' allowed-ips "$BOX/32,$IPV4/32"
ip -n cbpeer addr add "$PEER/32" dev wgpeer
ip -n cbpeer link set wgpeer up
ip -n cbpeer route add "$BOX/32" dev wgpeer
ip -n cbpeer route add "$IPV4/32" dev wgpeer
echo yes
EOS
)
    [ "$out" = yes ] && ok "a WireGuard peer with key A runs in the namespace cbpeer: outer address 2001:db8:cb::2, the box's at [2001:db8:cb::1]:51820, routes to $away_box and $away_box_ipv4" \
        || { no "the peer's namespace could not be set up: $(tr '\n' ' ' <<<"$out")"; return; }

    # 4. The handshake: the first ping through the tunnel starts it.
    ssh_run "ip netns exec cbpeer ping -c 3 -W 2 $away_box" >/dev/null 2>&1 && ok "a ping from the peer through the tunnel to $away_box is answered" \
        || no "the peer's ping through the tunnel to $away_box was not answered"
    out=$(away_script <<'EOS'
t=$(wg show wg-away latest-handshakes 2>&1 | awk -v a="$A" '$1 == a {print $2}')
[ "${t:-0}" -gt 0 ] 2>/dev/null || { echo "wg show wg-away latest-handshakes gives A '$t'"; exit; }
echo yes
EOS
)
    [ "$out" = yes ] && ok "wg show wg-away latest-handshakes gives A a handshake" || no "wg-away had no handshake with A: $out"
    ssh_run 'systemctl start camera-bridge-away-status.service' >/dev/null 2>&1 || true
    out=$(away_script <<'EOS'
jq -e 'any(.peers[]; .publicKey == env.A and .latestHandshake > 0 and .endpoint == "2001:db8:cb::2")' "$S" >/dev/null 2>&1 \
    || { echo "its peers: $(jq -c .peers "$S" 2>&1)"; exit; }
echo yes
EOS
)
    if [ "$out" = yes ]; then
        away_handshake=1
        ok "after camera-bridge-away-status.service, away.json gives A a latestHandshake and the endpoint 2001:db8:cb::2 (without its port)"
    else
        no "away.json does not report A's handshake from 2001:db8:cb::2: $out"
    fi

    # 5. HTTPS through the tunnel. The TLS front (nginx) starts only once a certificate is installed: a box without one gets a throw-away
    # self-signed certificate for this test, made as test-static.sh makes one for nginx -t, and loses it again at the end (away_cleanup).
    if ssh_run 'test -s /srv/system/tls/fullchain.pem && test -s /srv/system/tls/privkey.pem' >/dev/null 2>&1; then
        echo "        (the box has a certificate; nginx serves it)"
    else
        ssh_run 'test -d /srv/system/tls' >/dev/null 2>&1 || away_tls_dir=1
        away_cert=1
        ssh_run 'install -d -m 0700 /srv/system/tls && umask 077 && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout /srv/system/tls/privkey.pem -out /srv/system/tls/fullchain.pem -days 1 -subj /CN=cb-away-test' >/dev/null 2>&1 || true
    fi
    ssh_run 'systemctl start nginx.service' >/dev/null 2>&1 || true
    ssh_has 'systemctl is-active nginx.service' '^active$' && ok "the TLS front (nginx) runs$([ "$away_cert" -eq 0 ] || echo ' with a throw-away certificate')" \
        || no "nginx does not run: $(ssh_run 'journalctl -u nginx.service -n 5 --no-pager -o cat' 2>&1 | tr '\n' ' ')"
    ssh_has "ip netns exec cbpeer curl -sk --max-time 5 https://$away_box/api/v1/status | jq -e 'type == \"object\" and length > 0'" '^true$' \
        && ok "https://$away_box/api/v1/status answers JSON through the tunnel" || no "https://$away_box/api/v1/status did not answer JSON through the tunnel"
    ssh_has "ip netns exec cbpeer curl -sk --max-time 5 https://$away_box_ipv4/api/v1/status | jq -e 'type == \"object\" and length > 0'" '^true$' \
        && ok "https://$away_box_ipv4/api/v1/status (the box's home address) answers JSON through the tunnel" \
        || no "https://$away_box_ipv4/api/v1/status (the box's home address) did not answer JSON through the tunnel"

    # 6. Nothing else through the tunnel, although the daemon listens on port 80 and SSH is on in the VM.
    away_dropped "Plain HTTP to $away_box (the daemon's port 80) through the tunnel" "http://$away_box/api/v1/status" \
        "curl -s -o /dev/null -w '%{http_code}' --max-time 4 http://$away_box/api/v1/status" '^[1-5][0-9]{2}$' || true
    away_dropped "SSH (TCP 22) at $away_box through the tunnel" "http://$away_box:22/" \
        "timeout 4 bash -c 'exec 3<>/dev/tcp/$away_box/22 && head -c 4 <&3'" '^SSH-' || true
    away_dropped "Plain HTTP to the box's home address $away_box_ipv4 through the tunnel" "http://$away_box_ipv4/api/v1/status" \
        "curl -s -o /dev/null -w '%{http_code}' --max-time 4 http://$away_box_ipv4/api/v1/status" '^[1-5][0-9]{2}$' || true

    # 7. The outer address is not the local network: plain HTTP from it is dropped like any address on the internet, while its WireGuard
    # handshake on UDP 51820, which is open to any address, got through above.
    if away_dropped "Plain HTTP from the peer's outer address 2001:db8:cb::2 to the box's 2001:db8:cb::1 (outside the tunnel)" "http://[2001:db8:cb::1]/api/v1/status" \
        "curl -sg -o /dev/null -w '%{http_code}' --max-time 4 'http://[2001:db8:cb::1]/api/v1/status'" '^[1-5][0-9]{2}$'; then
        [ "$away_handshake" -eq 1 ] && ok "UDP 51820 is open to any address: the handshake came from 2001:db8:cb::2, which is not the local network" \
            || no "no handshake from 2001:db8:cb::2 was reported, so UDP 51820 is not shown to be open to an address outside the local network"
    fi

    # 8. Another list of devices: B alone, at the address A had. A's key must stop working at once; B's works from the same place.
    if ! away_request "$(away_on "$away_b")"; then no "Away from home could not be given another list of devices (B alone)"; return; fi
    out=$(ssh_run 'wg show wg-away peers' 2>&1 || true)
    [ "$out" = "$away_b" ] && ok "another list of devices: wg-away now holds exactly B" || no "wg-away holds these peers instead of B alone: $(tr '\n' ' ' <<<"$out")"
    if ! away_peer_as a; then no "the peer could not take key A again"
    elif away_ping; then no "A, the device that was removed, still reaches the box through the tunnel"
    elif ! away_peer_as b; then no "the peer could not take key B"
    elif ! away_ping; then no "B, the device now listed, does not reach the box through the tunnel"
    else ok "A, the device that was removed, no longer reaches the box (its ping goes unanswered), while B gets through from the same place"
    fi

    # 9. What a boot does: networkd's files in /run are gone and the interface with them, and camera-bridge-away.service makes both again from
    # what is kept. Each restart below must give the units a new invocation id, so no check passes on a unit that never ran again.
    pub=$(ssh_run 'wg show wg-away public-key' 2>/dev/null || true)
    id_away=$(away_id camera-bridge-away.service)
    if ! out=$(ssh_run 'networkctl delete wg-away && systemctl restart camera-bridge-away.service' 2>&1); then
        no "networkctl delete wg-away or the restart of camera-bridge-away.service failed: $(tr '\n' ' ' <<<"$out")"
    elif ! away_restarted camera-bridge-away.service "$id_away"; then
        no "camera-bridge-away.service did not start again (its invocation id stayed ${id_away:-unknown})"
    elif away_wait 15 'ip -o link show dev wg-away' '[<,]UP[,>]' && [ -n "$pub" ] && [ "$(ssh_run 'wg show wg-away public-key' 2>/dev/null || true)" = "$pub" ] \
        && [ "$(ssh_run 'wg show wg-away peers' 2>/dev/null || true)" = "$away_b" ]; then
        ok "after networkctl delete wg-away, camera-bridge-away.service started again and made wg-away again with the same public key and B"
    else
        no "camera-bridge-away.service did not make wg-away again as it was (public key ${pub:-unknown}; now: $(ssh_run 'wg show wg-away public-key; wg show wg-away peers' 2>&1 | tr '\n' ' '))"
    fi
    away_peer_as b && away_ping && ok "B's ping through the tunnel is answered again" || no "B's ping through the tunnel is not answered after the restart"
    # A restart of the firewall empties its sets. camera-bridge-away.service follows it (PartOf=nftables.service): it takes the tunnel down with
    # the chain and puts the tunnel and the port back.
    id_nft=$(away_id nftables.service) id_away=$(away_id camera-bridge-away.service)
    if ! out=$(away_firewall restart nftables.service); then
        no "systemctl restart nftables.service failed: $out"
    elif ! away_restarted nftables.service "$id_nft" || ! away_restarted camera-bridge-away.service "$id_away"; then
        no "a restart of the firewall did not start nftables.service and camera-bridge-away.service again (their invocation ids stayed)"
    elif away_wait 15 "jq -r .state $away_status" '^ok$' && ssh_has 'nft list set inet camera_bridge away_port' 'elements = \{ 51820 \}' \
        && ssh_has 'ip -o link show dev wg-away' '[<,]UP[,>]' && [ "$(ssh_run 'wg show wg-away peers' 2>/dev/null || true)" = "$away_b" ]; then
        ok "a restart of the firewall (nftables.service, camera-bridge-away.service after it) brought wg-away with B, 51820 in away_port and the ok status back"
    else
        no "after a restart of the firewall the tunnel is not back: $(ssh_run "nft list set inet camera_bridge away_port | grep elements; ip -o link show dev wg-away; jq -c '{state, message}' $away_status" 2>&1 | tr '\n' ' ')"
    fi
    away_peer_as b && away_ping && ok "B's ping through the tunnel is answered after the firewall's restart" || no "B's ping through the tunnel is not answered after the firewall's restart"
    # A reload of the firewall loads its rules again too, which empties away_port, and camera-bridge-away.service follows it
    # (ReloadPropagatedFrom=nftables.service) with cb-away apply. systemd's record of both units' last ExecReload= run must change, and both
    # runs must end well (camera-bridge-away.service's may still be going when systemctl returns: away_reloaded waits for its end).
    mark_nft=$(away_reload_mark nftables.service) mark_away=$(away_reload_mark camera-bridge-away.service)
    if ! out=$(away_firewall reload nftables.service); then
        no "systemctl reload nftables.service failed: $out"
    elif ! away_reloaded nftables.service "$mark_nft" || ! away_reloaded camera-bridge-away.service "$mark_away"; then
        no "a reload of the firewall did not run the ExecReload= of nftables.service and camera-bridge-away.service to a good end within 15 s (pids before: ${mark_nft:-?} and ${mark_away:-?}; now: $(away_reload_record nftables.service) and $(away_reload_record camera-bridge-away.service))"
    elif away_wait 15 'nft list set inet camera_bridge away_port' 'elements = \{ 51820 \}' && away_peer_as b && away_ping; then
        ok "a reload of the firewall, which camera-bridge-away.service followed, left 51820 in away_port, and B's ping is answered"
    else
        no "after a reload of the firewall: $(ssh_run "nft list set inet camera_bridge away_port | grep elements; jq -c '{state, message}' $away_status" 2>&1 | tr '\n' ' ')"
    fi
    # A stopped firewall flushes the chain that keeps the tunnel's devices to the HTTPS page, so the tunnel must go with it (cb-away down, run by
    # camera-bridge-away.service's stop) and the status must say failed. A moment's wait first: networkd would make wg-away again shortly after
    # a reload that still found its netdev file. Then the firewall and the units that stopped with it are started again.
    id_nft=$(away_id nftables.service) id_away=$(away_id camera-bridge-away.service)
    out=$(ssh_run 'systemctl stop nftables.service' 2>&1) || no "systemctl stop nftables.service failed: $(tr '\n' ' ' <<<"$out")"
    sleep 3
    out=$(away_script <<'EOS'
state=$(systemctl is-active camera-bridge-away.service)
[ "$state" = inactive ] || { echo "camera-bridge-away.service is $state"; exit; }
if ip link show wg-away >/dev/null 2>&1; then echo "wg-away is still there"; exit; fi
jq -e '.state == "failed"' "$S" >/dev/null 2>&1 || { echo "away.json: $(head -c 300 "$S" 2>&1)"; exit; }
echo "yes $(jq -r .message "$S")"
EOS
)
    case $out in
        "yes "*) ok "with the firewall stopped, camera-bridge-away.service stopped too: no wg-away, and away.json says failed (\"${out#yes }\")" ;;
        *) no "with the firewall stopped the tunnel did not go: $out" ;;
    esac
    if ! out=$(away_firewall start nftables.service camera-bridge-lan-prefixes.service camera-bridge-guard.service camera-bridge-away.service); then
        no "the firewall and the units that stopped with it did not start again: $out"
    elif ! away_restarted nftables.service "$id_nft" || ! away_restarted camera-bridge-away.service "$id_away"; then
        no "nftables.service and camera-bridge-away.service did not start again (their invocation ids stayed)"
    elif away_wait 15 "jq -r .state $away_status" '^ok$' && ssh_has 'nft list set inet camera_bridge away_port' 'elements = \{ 51820 \}' \
        && [ "$(ssh_run 'wg show wg-away peers' 2>/dev/null || true)" = "$away_b" ] && away_peer_as b && away_ping; then
        ok "the firewall started again and camera-bridge-away.service brought the tunnel back: B's ping is answered"
    else
        no "the tunnel did not come back after the firewall was started again: $(ssh_run "jq -c '{state, message}' $away_status" 2>&1)"
    fi

    # 10. Off removes everything: the files networkd reads go first, so its reload cannot make the interface again, which a moment's wait shows.
    if ! away_request '{"on": false}'; then no "Away from home could not be turned off: the away-set job did not end ok"; return; fi
    sleep 3
    out=$(away_script <<'EOS'
if ip link show wg-away >/dev/null 2>&1; then echo "wg-away is still there"; exit; fi
listing=$(nft list set inet camera_bridge away_port 2>&1) || { echo "no set away_port: $listing"; exit; }
if grep -q elements <<<"$listing"; then echo "away_port still holds $(grep elements <<<"$listing")"; exit; fi
for f in /srv/system/away/private.key /srv/system/away/state.json; do [ ! -e "$f" ] || { echo "$f is still there"; exit; }; done
if compgen -G '/run/systemd/network/50-wg-away.*' >/dev/null; then echo "$(echo /run/systemd/network/50-wg-away.*) still there"; exit; fi
state=$(systemctl is-active camera-bridge-away-status.timer)
[ "$state" = inactive ] || { echo "the status timer is $state"; exit; }
jq -e '.state == "off" and .publicKey == null and .peers == []' "$S" >/dev/null 2>&1 || { echo "away.json: $(head -c 300 "$S" 2>&1)"; exit; }
echo yes
EOS
)
    [ "$out" = yes ] && ok "turned off: no wg-away, an empty away_port, no private.key or state.json, no 50-wg-away.* for networkd, the timer inactive, away.json off" \
        || no "turning Away from home off left something behind: $out"
}

# away_cleanup: the peer's namespace (its veth end, and with it the box's end and its WireGuard interface), the test keys and a throw-away
# certificate with the nginx started for it go. Away from home is turned off first when the test stopped while it was on.
away_cleanup() {
    local out
    if ! ssh_has "jq -r .state $away_status" '^off$'; then
        away_request '{"on": false}' || no "Away from home could not be turned off after the test stopped early"
    fi
    ssh_run "ip netns del cbpeer; rm -rf $away_keys" >/dev/null 2>&1 || true
    # The namespace's devices go when the kernel frees it, a moment after ip netns del.
    away_wait 10 'ip link show cbv0 >/dev/null 2>&1 || echo gone' '^gone$' || true
    out=$(away_script <<'EOS'
if ip netns list | grep -qw cbpeer; then echo "the namespace cbpeer is still there"; exit; fi
if ip link show cbv0 >/dev/null 2>&1; then echo "the veth end cbv0 is still there"; exit; fi
if [ -e "$KEYS" ]; then echo "$KEYS is still there"; exit; fi
echo yes
EOS
)
    [ "$out" = yes ] && ok "the peer's namespace, its veth pair and the test keys are gone" || no "the away test left something behind: $out"
    [ "$away_cert" -eq 1 ] || return 0
    # Only the test's own certificate goes, with the nginx started for it: the secure address may have installed a real one since, which stays.
    out=$(away_script <<'EOS'
f=/srv/system/tls/fullchain.pem k=/srv/system/tls/privkey.pem
[ -e "$f" ] || { echo "the throw-away certificate went missing during the test"; exit; }
openssl x509 -noout -subject -in "$f" 2>/dev/null | grep -Eq 'CN ?= ?cb-away-test$' || { echo other; exit; }
systemctl stop nginx.service && rm -f "$f" "$k" || exit
if [ -e "$f" ] || [ -e "$k" ] || systemctl is-active --quiet nginx.service; then echo "a certificate file or nginx is still there"; exit; fi
echo removed
EOS
)
    case $out in
        removed)
            [ "$away_tls_dir" -eq 0 ] || ssh_run 'rmdir /srv/system/tls' >/dev/null 2>&1 || true
            ok "the throw-away certificate (CN=cb-away-test) is gone and nginx stopped again" ;;
        other) echo "        (the certificate in /srv/system/tls is no longer the test's own: it stays, and so does nginx)" ;;
        *) no "the throw-away certificate was not removed: $out" ;;
    esac
}

# away_block_websites: while the card is turned on and off, the box reaches no web server on the internet. Turning Away from home off asks the
# website to delete the box's away record; a box this script boots asks the stand-in (start_website, at 10.0.2.2:$website_port, which the
# table lets through), and the table is the second guard, for an image that would ignore the credential cb.test.website. A throw-away table,
# cb_away_test, answers every connection the box opens to TCP 443 outside the private, link-local and loopback ranges with a reset: such a call
# fails at once and stays owed, and the factory reset after this test erases the debt. It matches nothing that leaves through lo (the box's own
# 443) and no other port (SSH). A timer on the box deletes the table after 10 minutes should this script never get to it.
away_block_websites() {
    local out
    out=$(away_script <<'EOS'
systemctl stop cb-away-test-unblock.timer >/dev/null 2>&1
systemctl reset-failed cb-away-test-unblock.timer cb-away-test-unblock.service >/dev/null 2>&1
nft delete table inet cb_away_test >/dev/null 2>&1
nft -f - <<'NFT' || exit
table inet cb_away_test {
	chain out {
		type filter hook output priority filter; policy accept;
		oifname "lo" accept
		ip daddr != { 10.0.0.0/8, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16 } tcp dport 443 counter reject with tcp reset
		ip6 daddr != { ::1, fc00::/7, fe80::/10, fec0::/10 } tcp dport 443 counter reject with tcp reset
	}
}
NFT
systemd-run --quiet --collect --unit=cb-away-test-unblock --on-active=10min nft delete table inet cb_away_test || exit
[ "$(nft list chain inet cb_away_test out 2>/dev/null | grep -c 'tcp dport 443 counter packets [0-9]* bytes [0-9]* reject with tcp reset')" = 2 ] \
    || { echo "the table is not as written: $(nft list chain inet cb_away_test out 2>&1 | tr '\n' ' ')"; exit; }
echo yes
EOS
)
    [ "$out" = yes ] && ok "a throw-away table (cb_away_test) refuses the box's outbound HTTPS to the internet while the card is turned on and off" \
        || { no "the throw-away table that keeps the box off the internet's web servers is not in place, so the card is not turned on and off: $out"; return 1; }
}

# away_unblock_websites: deletes the throw-away table and its timer, and says how many packets the table refused. It is run whatever happened
# before it, and when there is no table it only checks that there is none.
away_unblock_websites() {
    local out
    out=$(away_script <<'EOS'
n=$(nft list chain inet cb_away_test out 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "packets") s += $(i + 1)} END {print s + 0}')
nft delete table inet cb_away_test >/dev/null 2>&1
systemctl stop cb-away-test-unblock.timer >/dev/null 2>&1
if nft list table inet cb_away_test >/dev/null 2>&1; then echo "it is still there"; exit; fi
echo "yes $n"
EOS
)
    case $out in
        "yes "*) ok "the throw-away table is gone again (it refused ${out#yes } packets to TCP 443 on the internet)" ;;
        *) no "the throw-away table could not be removed: $out" ;;
    esac
}

# away_card: the daemon's side, through the page's routes with the owner's session. The card shows the box's global IPv6 address only while
# Away from home is on, so it is turned on and off as the page does, and the daemon's own away-set requests go through cb-away too. With an
# address on the box the card names it; without one it says no_ipv6, which a VM without a global address shows whether the daemon could read
# the IPv6 default route or not. So the read itself is checked first, inside the daemon's own sandbox: /proc/self/net/ipv6_route, since its
# unit's ProcSubset=pid hides /proc/net. The card is turned on and off only behind the throw-away table (away_block_websites), which comes down
# again whatever the card did.
away_card() {
    local out want
    # nsenter joins the daemon's mount namespace, where /proc is its own (ProtectProc=invisible, ProcSubset=pid), as the daemon's user.
    out=$(away_script <<'EOS'
pid=$(systemctl show camerabridged -p MainPID --value)
[[ $pid =~ ^[1-9][0-9]*$ ]] || { echo "camerabridged has no main process"; exit; }
view=$(nsenter -t "$pid" -m -S "$(id -u camerabridge)" -G "$(id -g camerabridge)" -- sh -c \
    'if [ -e /proc/net/ipv6_route ]; then echo visible; else echo hidden; fi; cat /proc/self/net/ipv6_route' 2>&1) \
    || { echo "nsenter into the daemon's sandbox failed: $view"; exit; }
[ "$(head -n 1 <<<"$view")" = hidden ] || { echo "/proc/net is visible in the daemon's sandbox (no ProcSubset=pid), so this is not the daemon's own view"; exit; }
[ "$(tail -n +2 <<<"$view" | grep -c .)" -gt 0 ] || { echo "/proc/self/net/ipv6_route is empty in the daemon's sandbox"; exit; }
inside=$(tail -n +2 <<<"$view" | awk '$1 ~ /^0+$/ && $2 == "00" && $10 != "lo" {print $10}' | sort -u | paste -sd ' ' -)
outside=$(ip -6 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}' | sort -u | paste -sd ' ' -)
[ "$inside" = "$outside" ] || { echo "the daemon's sandbox shows the IPv6 default route through '$inside', root through '$outside'"; exit; }
echo "yes ${outside:-none}"
EOS
)
    case $out in
        "yes "*) ok "in the daemon's sandbox, where /proc/net is hidden, its user reads /proc/self/net/ipv6_route and sees the IPv6 default route root sees (through: ${out#yes })" ;;
        *) no "the daemon's read of the IPv6 routes in its sandbox: $out" ;;
    esac
    if is_stub_daemon; then echo "  (the Settings card is skipped: this image has the stub daemon)"; return; fi
    # What root sees: the global unicast (2000::/3) addresses on the interface of the IPv6 default route, where the daemon looks for them.
    out=$(away_script <<'EOS'
echo looked
dev=$(ip -6 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
[[ $dev == eth* || $dev == en* || $dev == wl* ]] || exit
ip -6 -o addr show dev "$dev" scope global -tentative -dadfailed | awk '{split($4, a, "/"); print a[1]}' | grep -Ei '^[23][0-9a-f]{0,3}:' || true
EOS
)
    if [ "$(head -n 1 <<<"$out")" != looked ]; then no "root's look at the box's IPv6 addresses failed: $out"; return; fi
    want=$(tail -n +2 <<<"$out")
    echo "        global IPv6 addresses on the default route's interface: $(paste -sd ' ' - <<<"${want:-none}")"
    if away_block_websites; then away_card_page "$want"; fi
    away_unblock_websites
}

# away_card_page WANT: the page's client turns Away from home on and off and the card is checked against WANT, the box's global IPv6 addresses as
# root sees them (none: no_ipv6). After each turn the system must have followed the daemon's own away-set request.
away_card_page() {
    local want=$1 out line code on state address
    # The page's client: signs in (or sets the password on a box that has none) and prints one line per answer of the card:
    # LABEL STATUS ON STATE ADDRESS PROBLEM ("-" for none).
    cat >"$work/away-client.py" <<'PY'
import http.cookiejar, json, sys, urllib.error, urllib.request
port, password, phase = sys.argv[1], sys.argv[2], sys.argv[3]
base = "http://127.0.0.1:%s" % port
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
csrf = ""
def call(method, path, body=None):
    headers = {"Origin": base, "X-CSRF-Token": csrf}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    try:
        with opener.open(urllib.request.Request(base + path, data=data, headers=headers, method=method), timeout=100) as r:
            code, raw = r.status, r.read()
    except urllib.error.HTTPError as e:
        code, raw = e.code, e.read()
    try:
        return code, json.loads(raw or b"{}")
    except ValueError:
        return code, {}
code, info = call("GET", "/api/v1/session")
how = "setup" if info.get("setupRequired") else "login"
code, answer = call("POST", "/api/v1/auth/" + how, {"password": password})
csrf = answer.get("csrfToken", "")
print("signin", how, code)
def show(label, code, card):
    print(label, code, card.get("on"), card.get("state") or "-", card.get("address") or "-", card.get("problem") or card.get("message") or "-")
if phase == "on":
    show("before", *call("GET", "/api/v1/away"))
    show("on", *call("POST", "/api/v1/away", {"on": True}))
    show("again", *call("GET", "/api/v1/away"))
else:
    show("off", *call("POST", "/api/v1/away", {"on": False}))
PY
    ensure_admin_pw   # the daemon test and the nvr tests sign in with the same password
    out=$(python3 -I "$work/away-client.py" "$http_port" "$admin_pw" on 2>&1 || true)
    echo "$out" | sed 's/^/        /'
    grep -Eq '^signin (setup 201|login 200)$' <<<"$out" || { no "the page's client could not sign in: $(grep '^signin' <<<"$out" || echo "$out" | tail -n 1)"; return; }
    grep -q '^before 200 False off - -$' <<<"$out" && ok "GET /api/v1/away answers the Settings card with the owner's session: off" \
        || no "GET /api/v1/away did not answer the off card: $(grep '^before' <<<"$out" || true)"
    line=$(grep '^on ' <<<"$out" || true)
    read -r _ code on state address _ <<<"$line" || true
    if [ -z "$want" ]; then
        [ "$line" = "on 200 True no_ipv6 - -" ] && grep -q '^again 200 True no_ipv6 - -$' <<<"$out" \
            && ok "turned on through the page, the card says no_ipv6, as the box has no global IPv6 address on its default route's interface" \
            || no "the card does not say no_ipv6 although the box has no global IPv6 address: ${line:-no answer}"
    else
        [ "$code" = 200 ] && [ "$on" = True ] && [[ $state =~ ^(setup|working|address_changed)$ ]] && grep -qxiF -- "$address" <<<"$want" \
            && ok "turned on through the page, the card reports the box's global IPv6 address $address ($state)" \
            || no "the card does not report one of the box's global IPv6 addresses ($(paste -sd ' ' - <<<"$want")): ${line:-no answer}"
    fi
    out=$(away_script <<'EOS'
jq -e '.state == "ok" and .peers == [] and (.publicKey | length) == 44' "$S" >/dev/null 2>&1 || { echo "away.json: $(head -c 300 "$S" 2>&1)"; exit; }
ip -o -4 addr show dev wg-away 2>/dev/null | grep -Eq ' inet 10\.[0-9]{1,3}\.[0-9]{1,3}\.1/24 ' || { echo "wg-away: $(ip -o -4 addr show dev wg-away 2>&1)"; exit; }
nft list set inet camera_bridge away_port 2>/dev/null | grep -Eq 'elements = \{ 51820 \}' || { echo "51820 is not in away_port"; exit; }
echo yes
EOS
)
    [ "$out" = yes ] && ok "the daemon's own away-set request reached cb-away: wg-away is up in the subnet the daemon chose, with no devices yet, and 51820 is open" \
        || no "the daemon turned Away from home on, but the system did not follow: $out"
    out=$(python3 -I "$work/away-client.py" "$http_port" "$admin_pw" off 2>&1 || true)
    echo "$out" | sed 's/^/        /'
    grep -q '^off 200 False off - -$' <<<"$out" && ok "turned off through the page, the card says off" || no "turning Away from home off through the page answered: $(grep '^off' <<<"$out" || echo "$out" | tail -n 1)"
    sleep 3   # (as after the test's own off: networkd would make wg-away again a moment after a reload that still found its file)
    out=$(away_script <<'EOS'
if ip link show wg-away >/dev/null 2>&1; then echo "wg-away is still there"; exit; fi
listing=$(nft list set inet camera_bridge away_port 2>&1) || { echo "no set away_port: $listing"; exit; }
if grep -q elements <<<"$listing"; then echo "away_port still holds $(grep elements <<<"$listing")"; exit; fi
jq -e '.state == "off"' "$S" >/dev/null 2>&1 || { echo "away.json: $(head -c 300 "$S" 2>&1)"; exit; }
echo yes
EOS
)
    [ "$out" = yes ] && ok "the daemon's off reached cb-away too: no wg-away, an empty away_port, away.json off" || no "the daemon turned Away from home off, but the system did not follow: $out"
}


# --- the update test ------------------------------------------------------------------------------------------------------

# Release folder -> version (from cb-os_<version>_<arch>.efi).
dir_version() {
    local f
    f=$(ls "$1"/cb-os_*_"$arch".efi 2>/dev/null | head -1)
    [ -n "$f" ] || return 1
    basename "$f" | sed -e 's/^cb-os_//' -e "s/_$arch\\.efi\$//"
}

write_api_config() {
    # write_api_config CORRUPT DIR...   (CORRUPT: none|sig|efi)
    local corrupt=$1; shift
    python3 - "$work/api.json" "$corrupt" "$arch" "$@" <<'PY'
import json, os, sys
out, corrupt, arch, *dirs = sys.argv[1:]
releases = []
for d in dirs:
    efi = [f for f in os.listdir(d) if f.endswith("_%s.efi" % arch)][0]
    version = efi[len("cb-os_"):-len("_%s.efi" % arch)]
    releases.append({"tag": "os-v" + version, "dir": os.path.abspath(d)})
json.dump({"corrupt": corrupt, "releases": releases}, open(out, "w"))
PY
}

start_api() {
    cat >"$work/api.py" <<'PY'
import http.server, json, os, sys
CONFIG, PORT = sys.argv[1], int(sys.argv[2])

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, body, ctype="application/octet-stream"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        cfg = json.load(open(CONFIG))
        path = self.path.split("?")[0]
        host = self.headers.get("Host", "10.0.2.2:%d" % PORT)
        if path.endswith("/releases"):
            out = []
            for r in cfg["releases"]:
                assets = []
                for name in sorted(os.listdir(r["dir"])):
                    if os.path.isfile(os.path.join(r["dir"], name)):
                        assets.append({"name": name, "size": os.path.getsize(os.path.join(r["dir"], name)),
                                       "browser_download_url": "http://%s/dl/%s/%s" % (host, r["tag"], name)})
                out.append({"tag_name": r["tag"], "draft": False, "prerelease": False,
                            "html_url": "http://%s/release/%s" % (host, r["tag"]), "body": "test release", "assets": assets})
            return self.send(200, json.dumps(out).encode(), "application/json")
        if path.startswith("/dl/"):
            _, _, tag, name = path.split("/", 3)
            for r in cfg["releases"]:
                if r["tag"] == tag:
                    p = os.path.join(r["dir"], os.path.basename(name))
                    if os.path.isfile(p):
                        data = open(p, "rb").read()
                        c = cfg.get("corrupt", "none")
                        if c == "sig" and name == "SHA256SUMS.sig":
                            # flip a byte of the base64 signature on line 2 (line 1 is an unsigned comment)
                            i = data.index(b"\n") + 20
                            data = data[:i] + (b"A" if data[i:i + 1] != b"A" else b"B") + data[i + 1:]
                        if c == "efi" and name.endswith(".efi"):
                            data = bytes([data[0] ^ 0xFF]) + data[1:]
                        return self.send(200, data)
        self.send(404, b"not found")

http.server.ThreadingHTTPServer(("0.0.0.0", PORT), H).serve_forever()
PY
    python3 "$work/api.py" "$work/api.json" "$api_port" >/dev/null 2>&1 &
    api_pid=$!
}

reboot_vm() {
    ssh_run 'systemctl reboot' >/dev/null 2>&1 || true
    drop_ssh_master
    sleep 12
}

run_update_test() {
    local v1 v2 v3="" status n versions="" ver esp before_esp c deadline last_boot=""
    v2=$(dir_version "$update_dir") || { no "no cb-os_*_$arch.efi in $update_dir"; return; }
    if [ -n "$broken_dir" ]; then v3=$(dir_version "$broken_dir") || { no "no cb-os_*_$arch.efi in $broken_dir"; return; }; fi
    command -v python3 >/dev/null || { no "python3 is needed for the fake update server"; return; }

    write_api_config none "$update_dir"
    start_api
    fresh_vars
    start_vm yes "$work/disk.raw"
    wait_http "$boot_timeout" && wait_ssh || { no "VM did not come up for the update test"; dump_serial; return; }
    v1=$(ssh_run '. /etc/os-release; echo $IMAGE_VERSION')
    echo "  running version $v1; update candidate $v2${v3:+; broken candidate $v3}"

    ssh_run "printf 'CB_UPDATE_API=http://10.0.2.2:$api_port\\nCB_UPDATE_ALLOW_HTTP=1\\n' > /srv/system/update.conf"
    ssh_run 'cb-update check' >/dev/null 2>&1 || true
    status=$(ssh_run 'cat /run/camera-bridge/status/update.json')
    if grep -q '"updateAvailable": *true' <<<"$status"; then ok "update check finds version $v2"; else no "update check did not find $v2: $status"; return; fi

    esp=$(ssh_run 'bootctl --print-esp-path')
    before_esp=$(ssh_run "ls $esp/EFI/Linux")
    for c in sig efi; do
        write_api_config "$c" "$update_dir"
        if ssh_run 'cb-update apply' >/dev/null 2>&1; then no "tampered update ($c) was accepted!"; else ok "tampered update ($c) is refused"; fi
        [ "$(ssh_run "ls $esp/EFI/Linux")" = "$before_esp" ] && ok "tampered update ($c) wrote nothing to the boot partition" || no "boot partition changed after a refused update ($c)"
        ssh_has 'lsblk -nro PARTLABEL /dev/vda' '^_empty$' && ok "idle root slot untouched after refused update ($c)" || no "idle root slot was modified by a refused update ($c)"
    done

    write_api_config none "$update_dir"
    echo "  (applying $v2: download, verify, write; a few minutes)"
    ssh_run 'cb-update apply' 2>&1 | tail -3 | sed 's/^/        /' || true
    status=$(ssh_run 'cat /run/camera-bridge/status/update.json')
    if grep -q '"state": *"installed"' <<<"$status"; then ok "update $v2 installed into the idle slot"; else no "update not installed: $status"; return; fi
    # The daily check before the restart keeps saying "restart to use it" (it used to say "available" again, and offer the same download).
    ssh_run 'cb-update check' >/dev/null 2>&1 || true
    ssh_has 'cat /run/camera-bridge/status/update.json' '"state": *"installed"' && ssh_has 'cat /run/camera-bridge/status/update.json' '"rebootRequired": *true' \
        && ok "a check before the restart keeps the installed update waiting for the restart" || no "a check before the restart forgot the installed update"
    ssh_run "ls $esp/EFI/Linux" | sed 's/^/        /'
    ssh_has "ls $esp/EFI/Linux" "^cb-os_$v2\\+3(-0)?\\.efi\$" && ok "new boot entry has three tries (+3)" || no "new boot entry missing or without counter"
    ssh_has 'lsblk -nro PARTLABEL /dev/vda' "^cb-root_$v2\$" && ok "idle slot is now labelled cb-root_$v2" || no "slot label wrong"
    ssh_has 'lsblk -nro PARTLABEL /dev/vda' "^cb-root_$v1\$" && ok "running slot (cb-root_$v1) was not touched" || no "running slot label lost"

    reboot_vm
    wait_http "$boot_timeout" && wait_ssh || { no "no web UI after rebooting into $v2"; dump_serial; return; }
    ver=$(ssh_run '. /etc/os-release; echo $IMAGE_VERSION')
    [ "$ver" = "$v2" ] && ok "booted the new version $ver" || no "still running $ver after the update"
    ssh_has 'lsblk -nro PARTLABEL,MOUNTPOINTS /dev/vda' "cb-root_$v2 +/\$" && ok "running from the other root slot (cb-root_$v2)" || no "root slot did not switch"
    n=0
    while [ $n -lt 30 ]; do ssh_has "ls $esp/EFI/Linux" "^cb-os_$v2\\.efi\$" && break; n=$((n + 1)); sleep 2; done
    ssh_has "ls $esp/EFI/Linux" "^cb-os_$v2\\.efi\$" && ok "new version was blessed after a healthy boot (counter removed)" || no "new version was not blessed"

    if [ -n "$v3" ]; then
        echo "  (broken update $v3: the daemon never starts; expecting the box to restart by itself and fall back after three tries)"
        write_api_config none "$update_dir" "$broken_dir"
        ssh_run 'cb-update apply' >/dev/null 2>&1 || true
        if ssh_has 'cat /run/camera-bridge/status/update.json' '"state": *"installed"'; then ok "broken update $v3 installed"; else no "could not install $v3"; return; fi
        # One restart by hand starts the trial; every later one is the box's own: the health check fails and restarts it (cb-health-check
        # --after-failure), three times, and systemd-boot then starts $v2 again. Each failed boot takes the boot plus about 4 minutes of checking.
        reboot_vm
        versions="" ver="" n=0
        deadline=$(($(date +%s) + 3 * (boot_timeout + 420)))
        while [ "$(date +%s)" -lt "$deadline" ]; do
            ver=$(ssh_run '. /etc/os-release; echo $IMAGE_VERSION' 2>/dev/null || true)
            if [ -z "$ver" ]; then drop_ssh_master; sleep 10; continue; fi
            # One entry per boot: the boot id changes with every start.
            c=$(ssh_run 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)
            if [ -n "$c" ] && [ "$c" != "${last_boot:-}" ]; then last_boot=$c; versions="$versions $ver"; n=$((n + 1)); echo "        boot $n: version $ver"; fi
            [ "$ver" = "$v2" ] && break
            sleep 10
        done
        case $versions in
            *"$v3"*" $v2") ok "rolled back to $v2 by itself after the failed boots of $v3, nobody restarting it (sequence:$versions)" ;;
            *) no "the box did not come back on $v2 by itself (sequence:$versions)"; dump_serial; return ;;
        esac
        ssh_run "ls $esp/EFI/Linux" | sed 's/^/        /'
        ssh_has "ls $esp/EFI/Linux" "^cb-os_$v3\\+0-3\\.efi\$" && ok "the bad entry is kept but marked as used up after exactly three tries (+0-3)" || no "bad entry not marked +0-3"
        # The box notices the rollback at boot, says so, and never offers the version that failed again.
        ssh_has 'cat /srv/system/update-failed' "^$v3\$" && ok "the failed version $v3 is remembered" || no "the failed version was not remembered"
        ssh_has 'cat /run/camera-bridge/status/update.json' '"state": *"rolled-back"' && ssh_has 'cat /run/camera-bridge/status/update.json' "\"failedVersion\": *\"$v3\"" \
            && ok "update.json says the box went back from $v3" || no "update.json does not report the rollback"
        ssh_run 'cb-update check' >/dev/null 2>&1 || true
        ssh_has 'cat /run/camera-bridge/status/update.json' '"updateAvailable": *false' && ssh_has 'cat /run/camera-bridge/status/update.json' '"state": *"rolled-back"' \
            && ok "the failed version $v3 is not offered again" || no "the failed version is offered again: $(ssh_run 'cat /run/camera-bridge/status/update.json')"
    fi
    stop_vm
}

# ============================================================================================================================
start_website || die "the stand-in website did not start on 127.0.0.1:$website_port"
echo "==> the stand-in website answers on 127.0.0.1:$website_port; every boot is told to call it ($website_url), never www.camera-bridge.app"
echo "==> boot 1: first boot, no SSH credential"
fresh_vars
start_vm no "$work/disk.raw"
if wait_http "$boot_timeout"; then
    ok "web UI answers on port 80 (first boot, disk grown to $disk_size)"
else
    no "web UI did not answer within ${boot_timeout}s"; dump_serial; exit 1
fi
if selected ssh-off; then
    out=$(ssh_run true 2>&1 || true)
    case $out in
        *"Permission denied"*) no "SSH answered although it was never enabled" ;;
        *) ok "SSH is off by default (no answer from port 22: ${out:-no output})" ;;
    esac
fi
stop_vm

echo "==> boot 2: with an SSH credential (the image enables SSH for it)"
start_vm yes "$work/disk.raw"
wait_http "$boot_timeout" || { no "web UI did not answer on boot 2"; dump_serial; exit 1; }
wait_ssh || { no "SSH did not come up after the credential"; dump_serial; exit 1; }
ok "SSH came up through the provisioning credential"

if selected system; then
    echo "==> system checks"
    state=$(ssh_run 'systemctl is-system-running --wait' 2>&1 || true)
    [ "$state" = running ] && ok "systemd reports: running" || no "systemd reports: $state"
    failed_units=$(ssh_run 'systemctl --failed --no-legend --plain' || true)
    if [ -z "$failed_units" ]; then
        ok "no failed units"
    else
        no "failed units:"; echo "$failed_units" | sed 's/^/        /'
        for u in $(echo "$failed_units" | awk '{print $1}'); do ssh_run "journalctl -u $u -n 12 --no-pager" | sed 's/^/          | /'; done
    fi
    # network-online.target: our wait (Ethernet or Wi-Fi), not networkd's (it timed out and failed on every boot of a box on Wi-Fi);
    # pcrlock is masked (it failed on a TPM it cannot use). Without a network the wait gives up after its limit and still succeeds.
    ssh_has 'systemctl is-active camera-bridge-wait-online.service' '^active$' && ok "the boot waited for the network with camera-bridge-wait-online" || no "camera-bridge-wait-online did not run"
    ssh_has '{ systemctl is-enabled systemd-networkd-wait-online.service; systemctl list-unit-files "systemd-pcrlock-*.service" --no-legend | awk "{print \$2}"; } 2>&1 | sort -u | tr "\n" " "' '^masked $' \
        && ok "networkd's wait-online and every pcrlock unit are masked" || no "networkd's wait-online or a pcrlock unit is not masked"
    ssh_has 's=$(date +%s); unshare -n /usr/lib/camera-bridge/cb-wait-online 2 >/dev/null 2>&1 && echo "ok $(($(date +%s) - s))"' '^ok [234]$' \
        && ok "with no network the wait gives up after its limit and still succeeds" || no "the wait for the network fails or hangs with no network"
    ssh_has 'findmnt -no OPTIONS /' '(^|,)ro(,|$)' && ok "root file system is read-only" || no "root file system is not read-only"
    ssh_has 'findmnt -no FSTYPE /var' '^tmpfs$' && ok "/var is volatile (tmpfs)" || no "/var is not a tmpfs"
    ssh_run 'findmnt /srv && findmnt /var/lib/camera-bridge && findmnt /var/log/journal' >/dev/null && ok "data partition mounted at /srv and bound to /var/lib/camera-bridge and the journal" || no "data mounts missing"
    layout=$(ssh_run 'lsblk -bnro NAME,SIZE,PARTLABEL /dev/vda')
    echo "$layout" | sed 's/^/        /'
    [ "$(echo "$layout" | grep -c .)" -eq 5 ] && ok "disk has 4 partitions" || no "unexpected number of partitions"
    echo "$layout" | grep -q '_empty$' && ok "root slot B exists and is empty" || no "root slot B missing"
    data_bytes=$(ssh_run 'lsblk -bnro SIZE,PARTLABEL /dev/vda' | awk '$2 == "cb-data" {print $1}')
    [ "${data_bytes:-0}" -gt $((4 * 1024 * 1024 * 1024)) ] && ok "data partition grew on first boot ($((data_bytes / 1048576)) MiB)" || no "data partition did not grow (${data_bytes:-?} bytes)"
    fs_bytes=$(ssh_run "df -B1 --output=size /srv | tail -1" | tr -d ' ')
    [ "${fs_bytes:-0}" -gt $((3 * 1024 * 1024 * 1024)) ] && ok "data file system grew too ($((fs_bytes / 1048576)) MiB)" || no "data file system did not grow (${fs_bytes:-?})"
    [ "$(ssh_run hostname)" = camera-bridge ] && ok "hostname is camera-bridge" || no "hostname is $(ssh_run hostname)"
    ssh_run 'grep -q "^IMAGE_VERSION=" /etc/os-release' && ok "os-release carries IMAGE_VERSION=$(ssh_run '. /etc/os-release; echo $IMAGE_VERSION')" || no "no IMAGE_VERSION"
    ssh_has 'nft list chain inet camera_bridge input' 'policy drop' && ok "firewall: inbound default-deny is active" || no "firewall policy is not drop"
    ssh_has 'nft list set inet camera_bridge ssh_port' '22' && ok "firewall: port 22 open only because SSH is enabled" || no "ssh_port set does not contain 22"
    ssh_has 'ss -ltn' ':80 ' && ok "port 80 is listening" || no "nothing listens on port 80"
    ssh_run 'systemctl show camerabridged -p User -p WatchdogUSec -p NRestarts' | tr '\n' ' ' | sed 's/^/        /'; echo
    ssh_has 'stat -c %U /proc/$(systemctl show camerabridged -p MainPID --value)' '^camerabridge$' && ok "daemon runs as camerabridge, not root" || no "daemon user check failed"
    for u in avahi-daemon chrony nftables systemd-networkd systemd-resolved camera-bridge-request.path camera-bridge-update.timer; do
        ssh_run "systemctl is-active $u" >/dev/null 2>&1 && ok "$u is active" || no "$u is not active"
    done
    ssh_has 'journalctl -u avahi-daemon --no-pager' 'camera-bridge.local' && ok "avahi publishes camera-bridge.local" || no "avahi did not announce camera-bridge.local"
    ssh_has 'getent hosts camera-bridge.local' '.' && ok "the box looks up .local names (its own camera-bridge.local, through avahi)" || no "camera-bridge.local does not resolve on the box (libnss-mdns, /etc/nsswitch.conf)"
    ssh_has 'ip -4 -o addr show scope global' '.' && ok "DHCP gave the box an address" || no "no IPv4 address"
    ssh_has 'swapon --show=NAME --noheadings' 'zram' && ok "swap is zram" || no "no zram swap"
    ssh_has 'swapon --show=NAME --noheadings | grep -v zram | wc -l' '^0$' && ok "no swap file or partition" || no "a non-zram swap exists"
    esp=$(ssh_run 'bootctl --print-esp-path')
    ssh_run "ls $esp/EFI/Linux" | sed 's/^/        /'
    ssh_has "ls $esp/EFI/Linux" '^cb-os_[0-9.]+\.efi$' && ok "boot entry was blessed (no boot counter left in its name)" || no "boot entry still has a boot counter (bless-boot did not run?)"
    ssh_run 'test "$(stat -c %a:%U /var/lib/camera-bridge/secrets/master.key)" = "600:camerabridge" && test "$(stat -c %s /var/lib/camera-bridge/secrets/master.key)" = 32' && ok "secrets key exists (32 bytes, 0600, owned by the daemon user)" || no "secrets key missing or wrong mode"
    ssh_run 'test -e /var/lib/camera-bridge/first-run' && ok "first-run marker exists" || no "first-run marker missing"
    ssh_run 'test "$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null)" != x; ssh-keygen -lf /srv/system/ssh/ssh_host_ed25519_key.pub' >/dev/null 2>&1 && ok "SSH host key was generated on the box, not shipped" || no "no SSH host key"
    echo "        systemd-analyze security camerabridged: $(ssh_run 'systemd-analyze security camerabridged.service --no-pager 2>/dev/null | tail -1')"
fi

if selected persist; then
    echo "==> persistence across a reboot"
    key_before=$(ssh_run 'sha256sum /var/lib/camera-bridge/secrets/master.key | cut -d" " -f1')
    ssh_run 'echo persistent > /var/lib/camera-bridge/testfile; sync'
    # A line in the journal before the reboot. The VM's firmware has no product UUID, so each boot gets a new machine id and the journal a new
    # folder: only --merge (every folder) finds the line afterwards; --list-boots and -b see the current folder alone.
    journal_mark="cb-persist-$(date +%s)-$RANDOM"
    ssh_run "logger -t cb-test-persist $journal_mark && journalctl --flush && sync" >/dev/null 2>&1 || true
    ssh_run 'systemctl reboot' >/dev/null 2>&1 || true
    drop_ssh_master
    sleep 15
    wait_http "$boot_timeout" || { no "web UI did not come back after reboot"; dump_serial; exit 1; }
    wait_ssh || { no "ssh did not come back after reboot"; exit 1; }
    key_after=$(ssh_run 'sha256sum /var/lib/camera-bridge/secrets/master.key | cut -d" " -f1')
    [ "$key_before" = "$key_after" ] && ok "secrets key survived the reboot" || no "secrets key changed on reboot"
    [ "$(ssh_run 'cat /var/lib/camera-bridge/testfile')" = persistent ] && ok "data survived the reboot" || no "data lost on reboot"
    ssh_has 'journalctl --merge -t cb-test-persist -o cat --no-pager' "^$journal_mark\$" \
        && ok "the journal is persistent (a line written before the reboot is still there)" || no "journal not persistent (the line written before the reboot is gone)"
    ssh_run 'ls /var/log/journal | wc -l' | sed 's/^/        journal folders: /'
fi

# A boot that stops in emergency or rescue mode restarts by itself after 30 seconds (camera-bridge-emergency-reboot.service, pulled in by the
# targets' drop-ins), so boot counting can fall back. Rescue mode is entered on purpose here, from the running system; nobody touches the VM.
if selected rescue; then
    echo "==> rescue mode restarts the box by itself after 30 seconds"
    boot_before=$(ssh_run 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)
    ssh_run 'systemctl --no-block isolate rescue.target' >/dev/null 2>&1 || true
    drop_ssh_master
    sleep 35
    wait_http "$boot_timeout" || { no "the box did not come back from rescue mode by itself"; dump_serial; exit 1; }
    wait_ssh || { no "ssh did not come back after the restart from rescue mode"; exit 1; }
    boot_after=$(ssh_run 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)
    [ -n "$boot_before" ] && [ -n "$boot_after" ] && [ "$boot_before" != "$boot_after" ] && ok "rescue mode restarted the box by itself" \
        || no "the box did not restart from rescue mode (boot id ${boot_before:-?} then ${boot_after:-?})"
    # The boot id is the proof. What the unit logged is shown for the record: the boot before is in another journal folder (a new machine id
    # each boot, see persist), so only --merge reads it.
    ssh_run 'journalctl --merge -u camera-bridge-emergency-reboot.service --no-pager -o cat | tail -n 3' 2>/dev/null | sed 's/^/        journal: /' || true
fi

if selected daemon; then
    echo "==> the daemon (needs an image built with the real camerabridged, not --stub-daemon)"
    if is_stub_daemon; then
        echo "  (skipped: this image has the stub daemon)"
    else
        ssh_has 'systemctl show camerabridged -p Type -p ActiveState' 'Type=notify' && ssh_has 'systemctl is-active camerabridged' '^active$' && ok "camerabridged is a Type=notify service and active" || no "camerabridged is not active (or not Type=notify)"
        ssh_has 'systemctl show camerabridged -p WatchdogUSec --value' '^30s$|^30000000$' && ok "the watchdog is armed (WatchdogSec=30)" || no "no watchdog on camerabridged"
        ssh_has 'systemctl show camerabridged -p NRestarts --value' '^0$' && ok "the daemon never restarted since boot" || no "the daemon restarted"
        ssh_has 'journalctl -u camerabridged --no-pager -o cat' 'web interface listening on port 80' && ok "the daemon listens on port 80 (CAMERABRIDGE_HTTP_PORT)" || no "the daemon did not report port 80"
        ssh_has 'journalctl -u camerabridged --no-pager -o cat' 'privileged requests go to /run/camera-bridge/requests' && ok "the daemon found the OS request folder" || no "the daemon did not find the request folder"
        # The health service only runs on a boot with a try counter (an update); run it by hand, it is the same script (with a shorter wait for a
        # restart: the NRestarts check above already covers this boot).
        ssh_run 'CB_HEALTH_SETTLE=5 /usr/lib/camera-bridge/cb-health-check' >/dev/null 2>&1 && ssh_has 'cat /run/camera-bridge/status/health.json' '"state": *"ok"' && ok "the boot health check passes with the real daemon" || no "the boot health check failed with the real daemon"
        ssh_has 'curl -fsS http://127.0.0.1/api/v1/status' '"product" *: *"Camera Bridge OS"' && ok "GET /api/v1/status answers without sign-in" || no "/api/v1/status did not answer as the contract says"
        body=$(curl -fsS --max-time 5 "http://127.0.0.1:$http_port/" 2>/dev/null || true)
        case $body in *"<title>"*Camera*) ok "the web UI is served on port 80 (through the forwarded port)" ;; *) no "the web UI page was not served" ;; esac
        # The watchdog must keep being fed: three intervals later the service is still the same process.
        pid1=$(ssh_run 'systemctl show camerabridged -p MainPID --value')
        sleep 45
        pid2=$(ssh_run 'systemctl show camerabridged -p MainPID --value')
        [ -n "$pid1" ] && [ "$pid1" = "$pid2" ] && ok "the daemon is still the same process after 45 s (the watchdog is fed)" || no "the daemon was restarted (pid $pid1 -> $pid2)"
        ssh_run 'test "$(stat -c %a:%U /var/lib/camera-bridge/secrets/master.key)" = "600:camerabridge"' && ok "the daemon left the OS-made secrets key alone" || no "the secrets key changed owner or mode"
        # Through the web API: set a password, then ask for an update check. It must reach the root helper and come back with an answer.
        cat >"$work/api-client.py" <<'PY'
import http.cookiejar, json, sys, urllib.error, urllib.request
port, password = sys.argv[1], sys.argv[2]
base = "http://127.0.0.1:%s" % port
jar = http.cookiejar.CookieJar()
opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
csrf = ""
def call(method, path, body=None):
    headers = {"Origin": base, "Content-Type": "application/json", "X-CSRF-Token": csrf}
    data = json.dumps(body).encode() if body is not None else None
    try:
        with opener.open(urllib.request.Request(base + path, data=data, headers=headers, method=method), timeout=100) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")
code, answer = call("POST", "/api/v1/auth/setup", {"password": password})
csrf = answer.get("csrfToken", "")
print("setup", code)
code, answer = call("GET", "/api/v1/system")
print("system", code, answer.get("mode"), answer.get("canUpdate"), answer.get("canManage"), answer.get("version"), "ssh=%s" % answer.get("sshEnabled"))
code, answer = call("POST", "/api/v1/system/update", {"action": "check"})
print("check", code, answer.get("state") or answer.get("error"), "|", (answer.get("message") or "")[:160])
for wanted in (True, False):
    code, answer = call("POST", "/api/v1/system/auto-update", {"enabled": wanted})
    print("auto", wanted, code, answer.get("automaticUpdates"))
PY
        ensure_admin_pw   # the nvr tests sign in with the same password
        pw=$admin_pw
        out=$(python3 "$work/api-client.py" "$http_port" "$pw" 2>&1 || true)
        echo "$out" | sed 's/^/        /'
        grep -q '^setup 201' <<<"$out" && ok "first-run setup through the API" || no "setup through the API failed"
        grep -q '^system 200 installed True True' <<<"$out" && ok "the system page reports the OS (mode installed, can update, can manage)" || no "the system page does not see the OS"
        grep -q '^auto True 200 True' <<<"$out" && grep -q '^auto False 200 False' <<<"$out" && ok "automatic updates switched on and off through the API (the answer already shows the new state)" || no "automatic updates through the API did not work"
        grep -Eq '^check (200|409) ' <<<"$out" && ok "the update check came back (a status or the helper's own sentence)" || no "the update check did not come back"
        ssh_has 'cat /run/camera-bridge/status/update-check.json' '"state": *"(ok|failed)"' && ok "the request reached the root helper (status/update-check.json ends ok or failed)" || no "no status for the update-check request"
        ssh_has 'ls /run/camera-bridge/requests | wc -l' '^0$' && ok "the request folder is empty again (nothing left behind, no temporary files)" || no "request files were left behind"
        # Apple TVs (docs/linux/ARCHITECTURE.md, "Web API"): a TV asks for a code through the open routes (no cookie, as the app does), the signed-in
        # owner types the code in lower case with a space for the dash, the TV collects its key once and reads GET viewer with that header alone; the
        # key opens nothing else and nothing in the address; Remove ends it. The client prints one line per step.
        cat >"$work/viewer-client.py" <<'PY'
import http.cookiejar, json, sys, urllib.error, urllib.request
port, password = sys.argv[1], sys.argv[2]
base = "http://127.0.0.1:%s" % port
tv = urllib.request.build_opener(urllib.request.ProxyHandler({}))   # an Apple TV keeps no cookie
jar = http.cookiejar.CookieJar()
owner = urllib.request.build_opener(urllib.request.ProxyHandler({}), urllib.request.HTTPCookieProcessor(jar))
def call(opener, method, path, body=None, headers=None):
    sent = dict(headers or {})
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        sent["Content-Type"] = "application/json"
    try:
        with opener.open(urllib.request.Request(base + path, data=data, headers=sent, method=method), timeout=60) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")
code, answer = call(tv, "POST", "/api/v1/viewers/pair", {"name": "VM test TV", "device": "Apple TV 4K (VM test)"})
shown = answer.get("code") or ""
print("pair", code, shown, answer.get("expiresIn"), answer.get("interval"))
asking = {"request": answer.get("request"), "secret": answer.get("secret")}
code, answer = call(tv, "POST", "/api/v1/viewers/pair/status", asking)
print("waiting", code, answer.get("state"))
code, answer = call(owner, "POST", "/api/v1/auth/login", {"password": password}, {"Origin": base})
csrf = answer.get("csrfToken", "")
owner_headers = {"Origin": base, "X-CSRF-Token": csrf}
code, answer = call(owner, "POST", "/api/v1/viewers/approve", {"code": shown.lower().replace("-", " ")}, owner_headers)
added = answer.get("viewer") or {}
print("approve", code, added.get("name"))
code, answer = call(tv, "POST", "/api/v1/viewers/pair/status", asking)
key = answer.get("token") or ""
print("collect", code, answer.get("state"), len(key))
code, answer = call(tv, "POST", "/api/v1/viewers/pair/status", asking)
print("again", code, answer.get("code"))
code, answer = call(tv, "GET", "/api/v1/viewer", None, {"Authorization": "Bearer " + key})
bridge = answer.get("bridge") or {}
print("viewer", code, bridge.get("id"), bridge.get("version"), len(answer.get("cameras") or []))
code, answer = call(tv, "GET", "/api/v1/settings", None, {"Authorization": "Bearer " + key})
print("elsewhere", code, answer.get("code"))
code, answer = call(tv, "GET", "/api/v1/viewer?token=" + key)
print("inaddress", code, answer.get("field"))
code, answer = call(owner, "DELETE", "/api/v1/viewers/" + str(added.get("id")), None, owner_headers)
print("removed", code)
code, answer = call(tv, "GET", "/api/v1/viewer", None, {"Authorization": "Bearer " + key})
print("gone", code, answer.get("code"))
PY
        vout=$(python3 -I "$work/viewer-client.py" "$http_port" "$pw" 2>&1 || true)
        echo "$vout" | sed 's/^/        /'
        grep -Eq '^pair 200 [BCDFGHJKLMNPQRSTVWXZ]{4}-[BCDFGHJKLMNPQRSTVWXZ]{4} 600 2$' <<<"$vout" && ok "an Apple TV asks for a code with no sign-in: 200, eight letters without vowels as XXXX-XXXX, valid for 600 s, asking again every 2 s" || no "the pairing request did not answer as the contract says"
        grep -q '^waiting 200 waiting$' <<<"$vout" && ok "its question before the owner has typed the code is answered \"waiting\"" || no "the TV's first question was not answered \"waiting\""
        grep -q '^approve 201 VM test TV$' <<<"$vout" && ok "the signed-in owner types the code (lower case, a space for the dash): 201, the TV is added with the name it sent" || no "the owner could not add the TV with its code"
        grep -q '^collect 200 approved 64$' <<<"$vout" && grep -q '^again 404 pairing_gone$' <<<"$vout" && ok "the TV collects its key once (64 hex); asking again is 404 pairing_gone" || no "the key was not handed over exactly once"
        grep -Eq '^viewer 200 [0-9a-f]{32} [0-9][0-9.]* [0-9]+$' <<<"$vout" && ok "GET /api/v1/viewer with only the key answers: the box's identity (32 hex), its version and its cameras" || no "GET /api/v1/viewer did not answer a TV's key"
        grep -q '^elsewhere 401 unauthorized$' <<<"$vout" && ok "the key opens no other route (GET /api/v1/settings is 401 unauthorized)" || no "a TV's key opened a route it must not"
        grep -q '^inaddress 400 token$' <<<"$vout" && ok "a key in the address is refused (400, field token)" || no "a key in the address was not refused"
        grep -q '^removed 204$' <<<"$vout" && grep -q '^gone 401 viewer_key$' <<<"$vout" && ok "Remove (204) ends the key at once: 401 viewer_key" || no "a removed TV's key still worked, or it could not be removed"
        # The announcement: avahi (asked with systemd's busctl; the image has no avahi-utils) resolves what the daemon registered under the name the
        # bridge has, and the TXT record carries the identity GET viewer gave. The VM sets no bridge name, so the instance is "Camera Bridge".
        # (The "--" is needed: without it busctl takes the -1 of "any interface" for an option.)
        viewer_line=$(grep '^viewer ' <<<"$vout" | head -1 || true)
        read -r _ _ viewer_id viewer_version _ <<<"$viewer_line" || true
        resolved=""
        for ((n = 0; n < 10; n++)); do
            resolved=$(ssh_run "busctl --json=short call org.freedesktop.Avahi / org.freedesktop.Avahi.Server ResolveService iisssiu -- -1 -1 'Camera Bridge' _camera-bridge._tcp local -1 0" 2>&1 || true)
            case $resolved in '{"type"'*) break ;; esac
            sleep 3
        done
        announced=$(python3 -I -c '
import json, sys
try:
    data = json.load(sys.stdin)["data"]
    txt = dict(bytes(entry).decode().partition("=")[::2] for entry in data[9])
    print(data[8], txt.get("id"), txt.get("name"), txt.get("v"), txt.get("api"))
except Exception as error:
    print("unreadable:", error)
' <<<"$resolved" 2>&1 || true)
        echo "        avahi: $announced"
        [ -n "${viewer_id:-}" ] && [ "$announced" = "80 $viewer_id Camera Bridge ${viewer_version:-} 1" ] && ok "avahi resolves _camera-bridge._tcp on port 80 with the id GET viewer gives, name Camera Bridge, v and api=1" || no "avahi does not resolve _camera-bridge._tcp as announced (${announced:-nothing}; ssh said: $(echo "$resolved" | head -c 200))"
        website_checks
        ssh_has 'journalctl -u camerabridged --no-pager -o cat' 'Sandbox|denied|Operation not permitted' && no "the daemon logged a sandbox or permission problem" || ok "no sandbox or permission errors in the daemon's log"
    fi
fi

if selected nvr; then
    echo "==> the NVR: record, read it back over HTTP, sound, the limits of the unit"
    if is_stub_daemon; then
        echo "  (skipped: this image has the stub daemon)"
    else
        nvr_setup
        cam=$(nvr_state camera | tr 'a-f' 'A-F')
        # What the daemon made on the data partition: as the camerabridge user, private, on the data partition itself.
        ssh_has "stat -c %U:%G:%a $rec" '^camerabridge:camerabridge:700$' && ok "the recordings folder was made by the daemon: camerabridge, mode 700" || no "the recordings folder is not camerabridge:camerabridge 700"
        [ "$(ssh_run "findmnt -no SOURCE -T $rec | sed 's/\[.*//'")" = "$(ssh_run "findmnt -no SOURCE /srv | sed 's/\[.*//'")" ] && ok "it is on the data partition" || no "the recordings folder is not on the data partition"
        # Besides the camera's folder only the hidden event log (.events/<camera>/<day>.jsonl, ArchiveEventLog) may be there.
        [ "$(ssh_run "ls -A $rec | grep -vx .events")" = "$cam" ] && ok "it holds one camera folder, named after the camera's ID in upper case (and the event log)" || no "the recordings folder holds: $(ssh_run "ls -A $rec" | tr '\n' ' ')"
        ssh_has "stat -c %U:%a $rec/.events 2>/dev/null || echo none" '^(camerabridge:700|none)$' && ok "the event log folder is private (camerabridge, 700) or not made yet" || no "the event log folder is not camerabridge 700"
        ssh_run "jq -e --arg id '$(nvr_state camera)' '(.id | ascii_downcase) == \$id and (.name | length) > 0' $rec/$cam/camera.json" >/dev/null 2>&1 && ok "camera.json names the camera (id and name)" || no "camera.json is missing or wrong"
        [ "$(ssh_run "ls $rec/$cam | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}\$' | tail -1")" = "$(ssh_run 'date -u +%F')" ] && ok "the day folder is today's date in UTC" || no "no day folder for today"
        names=$(ssh_run "find $rec/$cam -type f -name '*.mp4'")
        if [ -n "$names" ] && ! echo "$names" | grep -Evq '/[0-9]{4}-[0-9]{2}-[0-9]{2}/[0-9]{2}-[0-9]{2}-[0-9]{2}(-[0-9]+)?\.mp4$'; then ok "recordings are named <day>/<HH-mm-ss>.mp4"; else no "a recording is not named <day>/<HH-mm-ss>.mp4 (or there is none)"; fi
        [ -z "$(ssh_run "find $rec \\( -type f -o -type d \\) -perm /077")" ] && ok "every file is 0600 and every folder 0700" || no "a file or folder under the recordings is readable by others"
        nvr_phase fetch
        nvr_decode "$nvr_dir/served.mp4" "the served init segment and fragments"
        nvr_phase security
        nvr_phase sound-on
        nvr_decode "$nvr_dir/served-sound.mp4" "a file with sound as served (video only)"
        lines_before=$(nvr_journal_lines)
        nvr_burst
        lines_after=$(nvr_journal_lines)
        [ $((lines_after - lines_before)) -le 10 ] && ok "100 archive requests added $((lines_after - lines_before)) lines to the daemon's log" || no "100 archive requests added $((lines_after - lines_before)) lines to the daemon's log"
        # The unit is exactly what it was: recording needed no new right.
        props=$(ssh_run 'systemctl show camerabridged -p User -p ProtectSystem -p NoNewPrivileges -p UMask -p DevicePolicy' | sort | tr '\n' ' ')
        [ "$props" = "DevicePolicy=closed NoNewPrivileges=yes ProtectSystem=strict UMask=0077 User=camerabridge " ] && ok "the unit still says: camerabridge, ProtectSystem=strict, NoNewPrivileges, UMask=0077, DevicePolicy=closed" || no "the unit's hardening changed: $props"
        [ "$(ssh_run 'systemctl show camerabridged -p ReadWritePaths --value | tr " " "\n" | sort | tr "\n" " "')" = "/run/camera-bridge/requests /var/lib/camera-bridge " ] && ok "it may write /var/lib/camera-bridge and the request folder, nothing else" || no "ReadWritePaths of the unit is: $(ssh_run 'systemctl show camerabridged -p ReadWritePaths --value')"
        exposure=$(ssh_run 'systemd-analyze security camerabridged.service --no-pager 2>/dev/null | tail -1' || true)
        echo "        $exposure"
        case $exposure in *"Overall exposure level"*) ok "systemd-analyze security still reports on camerabridged" ;; *) no "systemd-analyze security printed: $exposure" ;; esac
        # The contract checker of T07 against the real box, all its groups: the same contract read by an independent tool.
        conformance="$HERE/../web-dev/conformance.mjs"
        if [ ! -f "$conformance" ]; then
            echo "  (conformance.mjs skipped: $conformance does not exist)"
        elif ! command -v node >/dev/null 2>&1 || [ "$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)" -lt 22 ]; then
            echo "  (conformance.mjs skipped: it needs Node 22 or newer on the host)"
        elif grep -qi '^x-cb-stand-in:' < <(curl -sS -D - -o /dev/null --max-time 5 "http://127.0.0.1:$http_port/api/v1/health" 2>/dev/null || true); then
            # test-nvr.py's FakeBox (its self-test, and the dry run of this script without a VM) answers what the phases above need, not the
            # whole contract, and says so in this header. The daemon never sends it, so on a box this branch is never taken.
            echo "  (conformance.mjs skipped on purpose: this server is the stand-in of test-nvr.py, not the daemon)"
        else
            conformance_status=0
            # Everything conformance.mjs asks, it asks one thing at a time, which a port forward carries; only its burst of 40 needs more. When the burst
            # ran inside the box (nvr_burst above), conformance.mjs leaves its own out (it reports that as skipped), so that nothing is asked of the
            # forward that it cannot do and no reset is mistaken for a finding.
            conformance_args=(--all)
            [ "${burst_from:-host}" != guest ] || conformance_args+=(--no-burst)
            CB_PASSWORD="$admin_pw" node "$conformance" "http://127.0.0.1:$http_port" "${conformance_args[@]}" >"$nvr_dir/conformance.txt" 2>&1 || conformance_status=$?
            echo "        $(tail -n 1 "$nvr_dir/conformance.txt" | cut -c1-200)"
            grep -A1 '^skip  admission' "$nvr_dir/conformance.txt" | cut -c1-200 | sed 's/^/        /' || true
            # A crash of the daemon is a finding of its own, never "a flaky test": it is said first, with the stack trace the journal kept.
            # (It reads the whole boot: a crash during the recording phases above is reported here too.)
            crash=$(ssh_run 'journalctl -b --no-pager -u camerabridged | grep -E "Main process exited, code=(killed|dumped)"' 2>/dev/null || true)
            if [ -n "$crash" ]; then
                no "the daemon crashed during the NVR tests: $(echo "$crash" | tail -1 | sed 's/.*Main process exited, //')"
                # The Swift runtime's backtrace (SWIFT_BACKTRACE in the unit): the crashed thread comes first. The kernel's line gives the
                # address of a trap (ud2 is SIGILL on x86-64) for addr2line against the daemon binary.
                # (-B 6: a try! or fatalError prints its "Fatal error" line just before.)
                ssh_run 'journalctl -b --no-pager -u camerabridged -o cat | grep -m1 -B 6 -A 60 "Program crashed"' 2>/dev/null | cut -c1-240 | sed 's/^/          | /' || true
                # (The line starts with the crashing thread's name, which can be one of the daemon's own threads.)
                ssh_run 'journalctl -b --no-pager -k -o cat | grep -E "traps: .* in camerabridged\[|camerabridged.*(invalid opcode|trap)"' 2>/dev/null | cut -c1-240 | sed 's/^/          | /' || true
                ssh_run 'journalctl -b --no-pager -t systemd-coredump -o cat | head -20' 2>/dev/null | cut -c1-240 | sed 's/^/          | /' || true
            fi
            # "Keep N days" waits until the kernel says the clock is synchronized, which the daemon reads with adjtimex (glibc makes it with
            # clock_adjtime); if its unit refused that, it says so once, at its first retention pass, long done by now.
            ssh_has 'journalctl -b --no-pager -u camerabridged -o cat' 'does not let Camera Bridge read whether its clock is synchronized' \
                && no "the daemon cannot read whether the clock is synchronized (its unit refuses adjtimex or clock_adjtime)" \
                || ok "the daemon can read whether the clock is synchronized (no refusal in its log)"
            # libdispatch writes a line for every new worker thread whose priority (nice -2 for user-initiated work) the unit may not set, and the
            # reads above made such threads; the unit's LogFilterPatterns= keeps the line out of the journal.
            ssh_has 'journalctl -b --no-pager -u camerabridged -o cat' 'Failed to set thread priority' \
                && no "libdispatch's 'Failed to set thread priority' lines reach the journal (the unit's LogFilterPatterns= did not drop them)" \
                || ok "libdispatch's line for each new worker thread stays out of the journal"
            if [ "$conformance_status" -eq 0 ]; then
                ok "conformance.mjs (T07) finds the box within the contract"
            else
                no "conformance.mjs (T07) exited with $conformance_status"
                grep FAIL "$nvr_dir/conformance.txt" | head -10 | cut -c1-240 | sed 's/^/          | /'
                mkdir -p "$nvr_dir/diag"; cp "$nvr_dir/conformance.txt" "$nvr_dir/diag/conformance.txt"
            fi
        fi
        ssh_run 'journalctl -u camerabridged -b --no-pager -o short-iso' >"$nvr_dir/journal.txt" 2>&1 || true
        if grep -Eq 'Sandbox|denied|Operation not permitted|EPERM' "$nvr_dir/journal.txt"; then no "the daemon logged a sandbox or permission problem"; grep -E 'Sandbox|denied|Operation not permitted|EPERM' "$nvr_dir/journal.txt" | head -3 | cut -c1-200 | sed 's/^/          | /'; else ok "no sandbox or permission errors in the daemon's log"; fi
        nvr_phase leakscan --journal "$nvr_dir/journal.txt"
        nvr_diag nvr
    fi
fi

if selected nvr-archive; then
    echo "==> the NVR: a large archive, a torn recording, start-up, retention, a reboot"
    if is_stub_daemon; then
        echo "  (skipped: this image has the stub daemon)"
    elif [ "$seed_files" -eq 0 ]; then
        echo "  (skipped: --seed-files 0)"
    else
        nvr_setup
        nvr_phase record-off
        # Every recording is closed (has its sidecar) once Record is off. Then take the sidecars, to choose the template from.
        n=0
        while [ $n -lt 30 ] && [ "$(ssh_run "find $rec -name '*.mp4' | wc -l" | tr -d ' ')" != "$(ssh_run "find $rec -name '*.cbidx' | wc -l" | tr -d ' ')" ]; do n=$((n + 1)); sleep 1; done
        [ "$(ssh_run "find $rec -name '*.mp4' | wc -l" | tr -d ' ')" = "$(ssh_run "find $rec -name '*.cbidx' | wc -l" | tr -d ' ')" ] && ok "every recording has its sidecar once Record is off ($(ssh_run "find $rec -name '*.mp4' | wc -l" | tr -d ' ') files)" || no "a recording has no sidecar 30 s after Record was switched off"
        rm -rf "$nvr_dir/closed" "$nvr_dir/seed"
        mkdir -p "$nvr_dir/closed"
        ssh_run "cd $rec && find . -name '*.cbidx' -print0 | tar --null -T - -cf -" | tar -C "$nvr_dir/closed" -xf -
        # Start-up time with the small archive of this run, then the same with the big one: the archive must not be on the way to READY=1.
        base_seconds=$(nvr_seconds restart)
        status_ok=0; curl -fsS --max-time 4 "http://127.0.0.1:$http_port/api/v1/status" >/dev/null 2>&1 && status_ok=1
        [ "$status_ok" -eq 1 ] && ok "after a restart the daemon said READY and /api/v1/status answered, $base_seconds s" || no "after a restart /api/v1/status did not answer"
        nvr_phase plan-seed --seed-files "$seed_files"
        # shellcheck disable=SC1091
        . "$nvr_dir/seed/plan.env"
        not_expired="-not -path '*/$OLD_FOREIGN_DAY/*' -not -path '*/$OLD_EMPTY_DAY/*'"
        ssh_run 'systemctl stop camerabridged' >/dev/null 2>&1 || true
        ssh_run 'rm -rf /var/lib/camera-bridge/nvr-seed; runuser -u camerabridge -- mkdir -m 700 /var/lib/camera-bridge/nvr-seed'
        tar --format=ustar -C "$nvr_dir/seed" -cf - manifest.txt sidecars | ssh_run 'runuser -u camerabridge -- tar -C /var/lib/camera-bridge/nvr-seed -xf -'
        { cat "$nvr_dir/seed/plan.env"; python3 -I "$HERE/test-nvr.py" vm-script --name tear; } | ssh_run 'runuser -u camerabridge -- bash -s' | sed 's/^/        /'
        ssh_run 'cat /var/lib/camera-bridge/nvr-seed/torn-head.mp4' >"$nvr_dir/torn-head.mp4"
        sha_before=$(ssh_run 'cat /var/lib/camera-bridge/nvr-seed/torn.sha')
        { cat "$nvr_dir/seed/plan.env"; python3 -I "$HERE/test-nvr.py" vm-script --name seed; } | ssh_run 'runuser -u camerabridge -- bash -s' | sed 's/^/        /'
        [ "$(ssh_run "find $rec/$CAM_DIR -type f -name '*.mp4' | wc -l" | tr -d ' ')" -ge $((SEED_N + OLD_N + 1)) ] && ok "$SEED_N recordings, $OLD_N expired ones and a torn one are on the data partition" || no "the seeded archive is not where it should be"
        start_seconds=$(nvr_seconds start)
        ok "the daemon said READY $start_seconds s after systemctl start with the big archive (after $base_seconds s with the small one)"
        [ "$start_seconds" -le $((base_seconds + 15)) ] && ok "the archive did not delay the start (limit: the small archive's time plus 15 s)" || no "start took $start_seconds s with the big archive against $base_seconds s with the small one"
        ssh_has 'systemctl show camerabridged -p ActiveState --value' '^active$' && ok "the unit is active (Type=notify: READY=1 was sent)" || no "the unit is not active"
        worst=0
        for n in 1 2 3 4 5 6 7 8 9 10 11 12; do
            t=$(curl -fsS -o /dev/null -w '%{time_total}' --max-time 3 "http://127.0.0.1:$http_port/api/v1/health" 2>/dev/null) || t=99
            [ "$(awk -v a="$t" -v b="$worst" 'BEGIN { print (a > b) }')" = 1 ] && worst=$t
            sleep 1
        done
        [ "$(awk -v a="$worst" 'BEGIN { print (a < 2) }')" = 1 ] && ok "/api/v1/health answered 12 times in the first 12 s, the slowest in ${worst}s, while the archive loaded" || no "/api/v1/health took ${worst}s while the archive loaded"
        nvr_phase wait-ready
        # The torn recording: cut to its last whole fragment, a new sidecar, nothing else changed.
        torn="$rec/$CAM_DIR/$TEAR_REL"
        [ "$(ssh_run "wc -c <$torn.mp4 | tr -d ' '")" = "$TEAR_KEEP" ] && ok "the torn recording was cut back to its last whole fragment ($TEAR_KEEP bytes)" || no "the torn recording is $(ssh_run "wc -c <$torn.mp4 | tr -d ' '") bytes, expected $TEAR_KEEP"
        [ "$(ssh_run "sha256sum $torn.mp4 | cut -d' ' -f1")" = "$sha_before" ] && ok "the bytes that were kept are the bytes that were recorded" || no "the repair changed the bytes it kept"
        ssh_run "cat $torn.cbidx" >"$nvr_dir/repaired.cbidx" 2>/dev/null || no "the torn recording has no sidecar after the repair"
        # Retention and the 9 and 10 day old recordings. "Keep N days" deletes nothing until the box knows its clock is right (the kernel says the
        # clock is synchronized, or the box has been up a day), nor for a day after its clock jumps forward. In this VM only chrony can make it
        # synchronized, by reaching a time server on the internet through QEMU's user network, which a runner or a computer offline may not allow.
        # So: up to 90 s for chrony, then wait-oldest expects retention to remove them, or, while the box says it waits, to keep them; it keeps
        # which as "aging". When the box says its age rule runs although chrony was not seen synchronized, test-nvr.py asks chrony again (ask-chrony).
        nvr_ask_chrony
        if ssh_run 'chronyc -n waitsync 45 0 0 2' >"$nvr_dir/chrony.txt" 2>&1; then clock=synchronized; else clock=unsynchronized; fi
        echo "        chrony after up to 90 s: $clock ($(tail -n 1 "$nvr_dir/chrony.txt" | cut -c1-120))"
        nvr_phase wait-oldest --clock "$clock"
        if [ "$(nvr_state aging)" = waited ]; then
            # The opposite: the expired recordings are still on the disk (counted before test-nvr.py asks the box why).
            nvr_phase expired --on-disk "$(nvr_expired_files)"
        else
            ssh_has "ls -A $rec/$CAM_DIR/$OLD_FOREIGN_DAY | tr '\n' ' '" '^00-00-01\.mp4 keep-me\.txt $' && ok "retention removed the expired recordings and left a foreign file and a link alone" || no "the expired day holds: $(ssh_run "ls -A $rec/$CAM_DIR/$OLD_FOREIGN_DAY" | tr '\n' ' ')"
            ssh_run "test ! -e $rec/$CAM_DIR/$OLD_EMPTY_DAY" && ok "a day folder that became empty was removed" || no "the empty day folder is still there"
        fi
        ssh_run "test -L $rec/$CAM_DIR/$OLD_FOREIGN_DAY/00-00-01.mp4 && test -f $rec/$CAM_DIR/$OLD_FOREIGN_DAY/keep-me.txt" && ok "the link and the foreign file are still what they were" || no "the link or the foreign file changed"
        [ "$(ssh_run "find $rec/$CAM_DIR -type f -name '*.mp4' | wc -l" | tr -d ' ')" -ge $((SEED_N + 1)) ] && ok "no recent recording was deleted (the size cap and the age rule left $SEED_N seeds alone)" || no "recent recordings are missing"
        nvr_phase verify-seed
        # Record again, then a clean reboot: everything closed before is still there, byte for byte, and Record is still on (the expired recordings
        # aside: a box that kept them may learn its clock after the reboot; persisted checks them).
        nvr_phase record-on --seconds 6
        ssh_run "cd $rec/$CAM_DIR && find . -name '*.cbidx' $not_expired -printf '%p %s\n' | sort" >"$nvr_dir/before.txt"
        if [ "$(nvr_state aging)" = waited ]; then
            # Still kept? Counted again right before the reboot: a box that learned its clock in this boot and deleted them must say so now, in
            # this boot. After the reboot its age rule waits again until it sees chrony synchronized, so persisted then expects the oldest seed.
            echo "        (the expired recordings, right before the reboot)"
            nvr_phase expired --on-disk "$(nvr_expired_files)"
        fi
        ssh_run 'systemctl reboot' >/dev/null 2>&1 || true
        drop_ssh_master
        sleep 15
        wait_http "$boot_timeout" || { no "web UI did not come back after the reboot"; dump_serial; exit 1; }
        wait_ssh || { no "ssh did not come back after the reboot"; exit 1; }
        ssh_run "cd $rec/$CAM_DIR && find . -name '*.cbidx' $not_expired -printf '%p %s\n' | sort" >"$nvr_dir/after.txt"
        [ -z "$(LC_ALL=C comm -23 <(LC_ALL=C sort "$nvr_dir/before.txt") <(LC_ALL=C sort "$nvr_dir/after.txt"))" ] && ok "after a reboot every recording that was closed before is there with the same size ($(wc -l <"$nvr_dir/before.txt" | tr -d ' ') sidecars)" || no "recordings changed or went missing across the reboot"
        nvr_phase persisted
        [ "$(nvr_state aging)" != waited ] || aging_untested=1   # kept to the end: said above the result
        nvr_phase wait-recording --seconds 6
        nvr_diag nvr-archive
    fi
fi

if selected nvr-faults; then
    echo "==> the NVR: free space, the banner, and a power cut while recording"
    if is_stub_daemon; then
        echo "  (skipped: this image has the stub daemon)"
    else
        nvr_setup
        nvr_phase wait-recording --seconds 6
        total=$(ssh_run "df -B1 --output=size /srv | tail -1" | tr -d ' ')
        floor=$(( total / 20 > 8589934592 ? total / 20 : 8589934592 ))
        avail=$(ssh_run "df -B1 --output=avail /srv | tail -1" | tr -d ' ')
        files_before=$(ssh_run "find $rec -name '*.mp4' $not_expired | wc -l" | tr -d ' ')   # (not nvr-archive's expired recordings)
        # 3 GiB above the floor: the low-space notice. Half a GiB below it: recording pauses, and nothing is deleted to make room.
        ssh_run "fallocate -l $((avail - floor - 3221225472)) /srv/system/nvr-ballast" && ok "free space is now about 3 GiB above the floor" || no "could not fill the data partition for the low-space check"
        nvr_phase notices --expect low
        ssh_run "fallocate -l $((avail - floor + 536870912)) /srv/system/nvr-ballast" || no "could not fill the data partition any further"
        nvr_phase notices --expect full
        [ "$(ssh_run "find $rec -name '*.mp4' $not_expired | wc -l" | tr -d ' ')" -ge "$files_before" ] && ok "nothing was deleted to make room" || no "recordings disappeared while the disk was full"
        ssh_run 'rm -f /srv/system/nvr-ballast'
        nvr_phase notices --expect none
        nvr_phase wait-recording --seconds 6
        # The power cut: more than 30 s into the open file, so that the recorder's fsync has run at least once.
        sleep 35
        open_file=$(ssh_run "ls -t $rec/*/*/*.mp4 | head -1")
        echo "  (power cut)"
        kill -9 "$qemu_pid" 2>/dev/null || true
        wait "$qemu_pid" 2>/dev/null || true
        kill_qemu_pidfile
        qemu_pid=""
        drop_ssh_master
        start_vm yes "$work/disk.raw"
        wait_http "$boot_timeout" || { no "web UI did not come back after the power cut"; dump_serial; exit 1; }
        wait_ssh || { no "ssh did not come back after the power cut"; exit 1; }
        ok "the box came back after the power cut"
        ssh_has 'systemctl show camerabridged -p NRestarts --value' '^0$' && ok "the daemon started once and stayed up" || no "the daemon restarted after the power cut"
        nvr_phase wait-ready
        side="${open_file%.mp4}.cbidx"
        size=$(ssh_run "wc -c <$open_file | tr -d ' '")
        if ssh_run "test -f $side"; then
            ssh_run "cat $side" >"$nvr_dir/cut.cbidx"
            nvr_phase check-sidecar --file "$nvr_dir/cut.cbidx" --size "$size"
        else
            no "the recording that was open at the power cut has no sidecar after the start"
        fi
        missing=$(ssh_run 'bash -s' <<'EOS'
cd /var/lib/camera-bridge/recordings
find . -name '*.mp4' -type f -size +0 | while IFS= read -r f; do [ -f "${f%.mp4}.cbidx" ] || echo "$f"; done
EOS
)
        [ "$(echo "$missing" | grep -c .)" -le 1 ] && ok "every recording has a sidecar except at most the one being written now" || no "recordings without a sidecar after the start: $(echo "$missing" | tr '\n' ' ')"
        nvr_phase wait-recording --seconds 6
        nvr_phase fetch
        nvr_diag nvr-faults
    fi
fi

if selected requests; then
    echo "==> requests from the web UI (privilege separation)"
    ssh_run 'rm -f /run/camera-bridge/status/auto-update.json'   # the daemon test may have left a finished one
    ssh_run "runuser -u camerabridge -- sh -c 'echo {\\\"enabled\\\":true} > /run/camera-bridge/requests/auto-update.json'"
    n=0; st=""
    while [ $n -lt 20 ]; do st=$(ssh_run 'cat /run/camera-bridge/status/auto-update.json 2>/dev/null' || true); case $st in *'"ok"'*) break ;; esac; n=$((n + 1)); sleep 1; done
    case $st in *'"ok"'*) ok "auto-update request was processed" ;; *) no "auto-update request not processed ($st)" ;; esac
    ssh_run 'test -e /srv/system/auto-update' && ok "auto-update flag was set by the root helper" || no "flag missing"
    ssh_run "runuser -u camerabridge -- sh -c 'echo {} > /run/camera-bridge/requests/evil.json; ln -s /etc/shadow /run/camera-bridge/requests/reboot.json; echo not-json > /run/camera-bridge/requests/poweroff.json'"
    sleep 5
    ssh_has 'ls /run/camera-bridge/requests | wc -l' '^0$' && ok "unknown names, symlinks and non-JSON requests were discarded" || no "junk requests were left behind"
    [ "$(ssh_run 'systemctl is-system-running' || true)" = running ] && ok "junk requests did not reboot or power off the box" || no "system state changed after junk requests"
    ssh_run "runuser -u camerabridge -- sh -c 'echo {\\\"enabled\\\":false} > /run/camera-bridge/requests/auto-update.json'"
    sleep 4
    ssh_run 'test ! -e /srv/system/auto-update' && ok "auto-update switched off again" || no "auto-update flag still set"
    ssh_run 'runuser -u camerabridge -- touch /srv/system/x' 2>/dev/null && no "daemon user can write /srv/system" || ok "daemon user cannot write the system folder"
    ssh_run 'runuser -u camerabridge -- cat /srv/system/ssh/authorized_keys' 2>/dev/null && no "daemon user can read the SSH keys folder" || ok "daemon user cannot read the SSH folder"
fi

if selected away; then
    echo "==> Away from home: the WireGuard tunnel, a peer from away in a network namespace, the firewall, the Settings card"
    away_pid=$(ssh_run 'systemctl show camerabridged -p MainPID --value' 2>/dev/null || true)
    run_away_test
    away_cleanup
    away_card
    # The firewall stopped and started, the tunnel came and went, and the daemon read the routes in its sandbox: it must have kept running.
    [ -n "$away_pid" ] && [ "$away_pid" != 0 ] && [ "$(ssh_run 'systemctl show camerabridged -p MainPID --value' 2>/dev/null || true)" = "$away_pid" ] \
        && ok "the daemon is still the same process after the away test" || no "the daemon was restarted during the away test (it was pid ${away_pid:-unknown})"
fi

if selected factory-reset; then
    echo "==> factory reset through the marker file on the boot partition"
    key_before=$(ssh_run 'sha256sum /var/lib/camera-bridge/secrets/master.key | cut -d" " -f1')
    esp=$(ssh_run 'bootctl --print-esp-path')
    recordings_before=$(ssh_run "find $rec -type f 2>/dev/null | wc -l" | tr -d ' ')
    if selected nvr || selected nvr-archive || selected nvr-faults; then
        if is_stub_daemon; then echo "  (no recordings are expected: the stub daemon records nothing)"
        elif [ "${recordings_before:-0}" -gt 0 ]; then ok "recordings exist before the factory reset ($recordings_before files)"
        else no "the nvr tests left no recordings to erase"; fi
    fi
    # A saved Wi-Fi network (its password is in the file) and a test update source must not survive either.
    ssh_run "printf '[connection]\\nid=Maple Cottage\\n[wifi-security]\\npsk=not-a-real-password\\n' > /srv/system/network-connections/test.nmconnection; chmod 0600 /srv/system/network-connections/test.nmconnection" >/dev/null 2>&1 || true
    # Nor Away from home's request and the box's VPN key. The request put here is a valid "on" one: cb-away's own apply at boot removes an
    # "off" or damaged state.json together with the key, which would pass the check after the reset without the reset.
    ssh_run "install -d -m 0700 /srv/system/away && umask 077 && printf '%s\\n' '{\"on\":true,\"port\":51820,\"subnet\":\"10.123.46.0/24\",\"peers\":[]}' >/srv/system/away/state.json && wg genkey >/srv/system/away/private.key && test -s /srv/system/away/private.key" >/dev/null 2>&1 \
        && ok "Away from home's request and the box's key are in /srv/system/away before the reset" || no "Away from home's request and key could not be put into /srv/system/away"
    ssh_run "echo keepme > /var/lib/camera-bridge/testfile; touch $esp/camera-bridge-factory-reset; sync; systemctl reboot" >/dev/null 2>&1 || true
    drop_ssh_master
    sleep 15
    wait_http "$boot_timeout" || { no "web UI did not come back after the reset"; dump_serial; exit 1; }
    wait_ssh || { no "ssh did not come back after the reset"; ssh_why; dump_serial; exit 1; }
    ssh_run 'test ! -e /var/lib/camera-bridge/testfile' && ok "settings were erased" || no "settings survived the factory reset"
    [ "$(ssh_run "find $rec -mindepth 1 2>/dev/null | wc -l" | tr -d ' ')" = 0 ] && ok "recordings were erased too (the folder is empty or gone)" || no "recordings survived the factory reset"
    ssh_run "test ! -e $esp/camera-bridge-factory-reset" && ok "marker file was removed (no reset loop)" || no "marker file still there"
    key_after=$(ssh_run 'sha256sum /var/lib/camera-bridge/secrets/master.key | cut -d" " -f1')
    [ "$key_before" != "$key_after" ] && ok "a new secrets key was generated" || no "secrets key unchanged"
    ssh_run 'test -e /var/lib/camera-bridge/first-run' && ok "first-run marker is back" || no "first-run marker missing after reset"
    [ "$(ssh_run 'find /srv/system/network-connections -mindepth 1 | wc -l' | tr -d ' ')" = 0 ] && ok "the saved Wi-Fi networks (and their passwords) were erased" || no "a saved Wi-Fi network survived the factory reset"
    # A real daemon's first look turns a kept "on" state off and deletes it (its own state is erased), which would hide a reset that missed
    # /srv/system/away. So no away-set job may have run in this boot either, and networkd may not have heard of wg-away.
    out=$(ssh_run 'bash -s' <<'EOS' 2>&1 || true
left=$(find /srv/system/away -mindepth 1 2>/dev/null | tr '\n' ' ')
[ -z "$left" ] || { echo "still in /srv/system/away: $left"; exit; }
[ ! -e /run/camera-bridge/status/away-set.json ] || { echo "an away-set job ran in this boot: $(head -c 200 /run/camera-bridge/status/away-set.json | tr -s '\n ' ' ')"; exit; }
n=$(journalctl -b -u systemd-networkd --no-pager -o cat 2>/dev/null | grep -c wg-away)
[ "$n" = 0 ] || { echo "networkd logged $n lines about wg-away in this boot"; exit; }
echo yes
EOS
)
    [ "$out" = yes ] && ok "Away from home's keys were erased: /srv/system/away is empty or gone, no away-set job ran and networkd made no wg-away in this boot" \
        || no "Away from home's request or key survived the factory reset: $out"
    [ "$(ssh_run 'journalctl --list-boots --no-pager 2>/dev/null | grep -c .' | tr -d ' ')" -le 2 ] && ok "the log of earlier boots was erased" || no "the log of earlier boots survived the factory reset"
fi

if selected wifi; then
    echo "==> Wi-Fi: saved networks, the Wi-Fi file on the boot partition, the setup hotspot (two simulated radios)"
    ssh_has 'systemctl is-active NetworkManager' '^active' && ok "NetworkManager runs" || no "NetworkManager is not running"
    ssh_has 'cat /run/camera-bridge/status/wifi.json' '"(online|searching|no-wifi)"' && ok "the Wi-Fi watcher reports a state" || no "no Wi-Fi state was written"
    ssh_has 'cat /run/camera-bridge/status/wifi.json' '"state": *"hotspot"' && no "a hotspot opened although a network cable is in" || ok "with a network cable no hotspot opens"
    if ssh_run 'modprobe mac80211_hwsim radios=2' >/dev/null 2>&1; then
        for _ in $(seq 1 20); do ssh_has 'nmcli -t -f TYPE,STATE device' '^wifi:(disconnected|unavailable)' && break; sleep 1; done
        ssh_run 'nmcli -t -f DEVICE,TYPE,STATE device' | sed 's/^/        /'
        esp=$(ssh_run 'bootctl --print-esp-path')
        ssh_run "printf 'network=TestNet\\r\\npassword=sesame-12345\\r\\n' > '$esp/Camera-Bridge-WiFi.TXT' && systemctl restart camera-bridge-wifi-import" || true
        ssh_has "ls '$esp'" 'Camera-Bridge-WiFi' && no "the Wi-Fi file is still on the boot partition" || ok "the Wi-Fi file was read and deleted"
        ssh_has 'nmcli -t -f NAME connection show' '^TestNet$' && ok "the network in the file was saved" || no "the network in the file was not saved"
        ssh_has 'journalctl --no-pager -b | grep -c sesame-12345' '^0$' && ok "the password never reached the log" || no "the Wi-Fi password is in the log!"
        ssh_run 'cb-wifi --forget TestNet; rm -f /srv/system/wifi-pending' >/dev/null 2>&1 || true
        ssh_run 'systemctl stop camera-bridge-wifi'   # it would close the hotspot at once: the VM has a network cable
        if ssh_run 'cb-wifi --hotspot-now' >/dev/null 2>&1; then
            ok "the setup hotspot opens on the first radio"
            hotspot=$(ssh_run "jq -r '.hotspot.ssid' /run/camera-bridge/status/wifi.json")
            case $hotspot in CameraBridge-????) ok "the hotspot is called $hotspot" ;; *) no "unexpected hotspot name '$hotspot'" ;; esac
            client=$(ssh_run "nmcli -t -f DEVICE,TYPE,STATE device | awk -F: '\$2==\"wifi\" && \$3!=\"connected\" {print \$1; exit}'")
            ssh_run "nmcli device wifi rescan ifname $client >/dev/null 2>&1; sleep 6; nmcli device wifi connect '$hotspot' ifname $client" | sed 's/^/        /' || true
            ssh_has "ip -4 addr show $client" 'inet 10\.42\.0\.' && ok "a phone (the second radio) gets an address from the hotspot" || no "the second radio got no address from the hotspot"
            ssh_has "resolvectl query -i $client captive.apple.com 2>&1" '10\.42\.0\.1' && ok "every name points at the box on the hotspot" || no "names do not point at the box"
            ssh_has "curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -H 'Host: captive.apple.com' http://10.42.0.1/hotspot-detect.html" '^302 http://10\.42\.0\.1/setup\.html$' \
                && ok "a captive-portal check is sent to the setup page" || no "the captive-portal check is not redirected"
            ssh_has "curl -s http://10.42.0.1/api/v1/setup/wifi" "$hotspot" && ok "the setup page's API answers on the hotspot" || no "the setup API does not answer"
            ssh_has "curl -s -o /dev/null -w '%{http_code}' http://10.42.0.1/setup.html" '^200$' && ok "setup.html is served" || no "setup.html is not served"
            ssh_run "nmcli device disconnect $client; nmcli connection down id cb-setup-hotspot; nmcli connection delete id '$hotspot'" >/dev/null 2>&1 || true
        else
            no "the setup hotspot did not open on a simulated radio"
        fi
        ssh_run 'systemctl start camera-bridge-wifi; modprobe -r mac80211_hwsim' >/dev/null 2>&1 || true
    else
        no "mac80211_hwsim is not available: the Wi-Fi test cannot run"
    fi
fi

if selected recording-drive; then
    echo "==> recording drive: record to a second (virtual) disk"
    stop_vm
    qemu-img create -f raw "$work/rec.raw" 70G >/dev/null
    fresh_vars
    start_vm yes "$work/disk.raw" "$work/rec.raw"
    wait_http "$boot_timeout" && wait_ssh || { no "VM with a recording disk did not come up"; dump_serial; exit 1; }
    ssh_run 'cb-recording-drive --list' | sed 's/^/        /'
    ssh_has 'cb-recording-drive --list --json' '"name": *"vdb"' && ok "the recording drive lists the second disk" || no "the second disk is not listed"
    [ "$(ssh_run "cb-recording-drive --list --json | jq -r '.disks[] | select(.name==\"vdb\") | .eligible'")" = true ] && ok "the second disk is usable" || no "the second disk is not usable"
    ssh_has 'cb-recording-drive --list --json' '"name": *"vda"' && [ "$(ssh_run "cb-recording-drive --list --json | jq -r '.disks[] | select(.name==\"vda\") | .eligible'")" = false ] && ok "the disk the system runs from is refused" || no "the boot disk is not refused"
    before=$(ssh_run 'sfdisk -d /dev/vdb 2>&1 | sha256sum' || true)
    out=$(ssh_run 'cb-recording-drive --device /dev/vdb --confirm "yes please" 2>&1' || true)
    case $out in *"does not match"*) ok "a wrong sentence is refused" ;; *) no "a wrong sentence was not refused: $out" ;; esac
    [ "$(ssh_run 'sfdisk -d /dev/vdb 2>&1 | sha256sum')" = "$before" ] && ok "a refused choice wrote nothing" || no "a refused choice changed the disk!"
    out=$(ssh_run 'cb-recording-drive --device /dev/vda --confirm "ERASE ALL DATA ON vda" 2>&1' || true)
    case $out in *"can't be used"*) ok "the boot disk cannot be erased" ;; *) no "the boot disk was not refused: $out" ;; esac
    ssh_run 'cb-recording-drive --device /dev/vdb --confirm "ERASE ALL DATA ON vdb" 2>&1' | tail -3 | sed 's/^/        /' || true
    [ "$(ssh_run 'findmnt -no SOURCE /var/lib/camera-bridge/recordings')" = /dev/vdb1 ] && ok "the drive is mounted where the recorder writes" || no "the drive is not mounted on the recordings folder"
    ssh_has 'cat /run/camera-bridge/status/recording-drive.json' '"mounted"' && ok "the status says mounted" || no "the status does not say mounted"
    ssh_run 'runuser -u camerabridge -- sh -c "echo on-the-drive > /var/lib/camera-bridge/recordings/probe && sync"' && ok "the engine's user can write to the drive" || no "the engine's user cannot write to the drive"
    ssh_has 'findmnt -no OPTIONS /var/lib/camera-bridge/recordings' 'noexec' && ok "the drive is mounted noexec" || no "the drive is not noexec"
    ssh_has 'systemctl is-active camerabridged' 'active' && ok "the engine runs with the drive" || no "the engine is not running after the drive was chosen"
    ssh_run 'systemctl reboot' >/dev/null 2>&1 || true
    drop_ssh_master
    sleep 15
    wait_http "$boot_timeout" && wait_ssh || { no "the box did not come back after a reboot with a recording drive"; dump_serial; exit 1; }
    [ "$(ssh_run 'findmnt -no SOURCE /var/lib/camera-bridge/recordings')" = /dev/vdb1 ] && ok "the drive is mounted again after a reboot" || no "the drive was not mounted after a reboot"
    [ "$(ssh_run 'cat /var/lib/camera-bridge/recordings/probe')" = on-the-drive ] && ok "what was written to the drive is still there" || no "the probe file is gone"
    stop_vm
    fresh_vars
    start_vm yes "$work/disk.raw"
    wait_http "$boot_timeout" && wait_ssh || { no "the box did not come up without its recording drive"; dump_serial; exit 1; }
    [ "$(ssh_run 'findmnt -no FSTYPE /var/lib/camera-bridge/recordings')" = tmpfs ] && ok "without the drive a read-only placeholder is in its place" || no "no placeholder where the drive was"
    ssh_run 'runuser -u camerabridge -- sh -c "echo x > /var/lib/camera-bridge/recordings/nope" 2>/dev/null' && no "the engine could write without the drive" || ok "nothing can be written without the drive"
    ssh_has 'cat /run/camera-bridge/status/recording-drive.json' '"missing"' && ok "the status says the drive is missing" || no "the status does not say missing"
    stop_vm
    fresh_vars
    start_vm yes "$work/disk.raw" "$work/rec.raw"
    wait_http "$boot_timeout" && wait_ssh || { no "the box did not come up with its drive back"; dump_serial; exit 1; }
    [ "$(ssh_run 'findmnt -no SOURCE /var/lib/camera-bridge/recordings')" = /dev/vdb1 ] && ok "the drive is back in place when plugged in again" || no "the drive was not mounted again"
    ssh_run 'cb-recording-drive --forget 2>&1' | tail -2 | sed 's/^/        /' || true
    [ -z "$(ssh_run 'findmnt -no SOURCE /var/lib/camera-bridge/recordings')" ] && ok "forgetting the drive puts recording back on the box's own disk" || no "the drive is still mounted after forgetting it"
    ssh_has 'cat /run/camera-bridge/status/recording-drive.json' '"internal"' && ok "the status says internal" || no "the status does not say internal"

    echo "==> archive drive: older recordings move to a second (virtual) disk"
    stop_vm
    qemu-img create -f raw "$work/arch.raw" 70G >/dev/null
    fresh_vars
    start_vm yes "$work/disk.raw" "$work/arch.raw"
    wait_http "$boot_timeout" && wait_ssh || { no "VM with an archive disk did not come up"; dump_serial; exit 1; }
    [ "$(ssh_run "cb-recording-drive --list --json | jq -r '.disks[] | select(.name==\"vdb\") | .archiveEligible'")" = true ] && ok "the archive form can use the second disk" || no "the second disk is not usable as the archive"
    before=$(ssh_run 'sfdisk -d /dev/vdb 2>&1 | sha256sum' || true)
    out=$(ssh_run 'cb-recording-drive --archive --device /dev/vdb --confirm "yes please" 2>&1' || true)
    case $out in *"does not match"*) ok "a wrong sentence is refused for the archive" ;; *) no "a wrong archive sentence was not refused: $out" ;; esac
    out=$(ssh_run 'cb-recording-drive --archive --device /dev/vda --confirm "ERASE ALL DATA ON vda" 2>&1' || true)
    case $out in *"can't be used"*) ok "the boot disk cannot be the archive" ;; *) no "the boot disk was not refused as the archive: $out" ;; esac
    [ "$(ssh_run 'sfdisk -d /dev/vdb 2>&1 | sha256sum')" = "$before" ] && ok "a refused archive choice wrote nothing" || no "a refused archive choice changed the disk!"
    started=$(ssh_run 'systemctl show -p ExecMainStartTimestampMonotonic --value camerabridged')
    ssh_run 'cb-recording-drive --archive --device /dev/vdb --confirm "ERASE ALL DATA ON vdb" 2>&1' | tail -2 | sed 's/^/        /' || true
    [ "$(ssh_run 'findmnt -no SOURCE /var/lib/camera-bridge/archive')" = /dev/vdb1 ] && ok "the archive drive is mounted on the archive's folder" || no "the archive drive is not mounted"
    ssh_has 'cat /run/camera-bridge/status/archive-drive.json' '"mounted"' && ok "the archive status says mounted" || no "the archive status does not say mounted"
    ssh_has 'cat /var/lib/camera-bridge/archive/.camera-bridge-archive' '"uuid"' && ok "the archive drive carries its marker" || no "the archive drive has no marker"
    ssh_run 'runuser -u camerabridge -- sh -c "echo on-the-archive > /var/lib/camera-bridge/archive/probe && sync"' && ok "the engine's user can write to the archive" || no "the engine's user cannot write to the archive"
    [ "$(ssh_run 'systemctl show -p ExecMainStartTimestampMonotonic --value camerabridged')" = "$started" ] && ok "the engine was not restarted for the archive" || no "the engine was restarted for the archive"
    sleep 10
    ssh_has 'journalctl -u camerabridged --no-pager' 'The archive drive is connected' && ok "the running engine found the archive drive by itself" || no "the engine did not notice the archive drive"
    stop_vm
    fresh_vars
    start_vm yes "$work/disk.raw"
    wait_http "$boot_timeout" && wait_ssh || { no "the box did not come up without its archive drive"; dump_serial; exit 1; }
    [ "$(ssh_run 'findmnt -no FSTYPE /var/lib/camera-bridge/archive')" = tmpfs ] && ok "without the archive drive a read-only placeholder is in its place" || no "no placeholder where the archive drive was"
    ssh_run 'runuser -u camerabridge -- sh -c "echo x > /var/lib/camera-bridge/archive/nope" 2>/dev/null' && no "the engine could write without the archive drive" || ok "nothing can be written to the archive's folder without the drive"
    ssh_has 'cat /run/camera-bridge/status/archive-drive.json' '"missing"' && ok "the archive status says missing" || no "the archive status does not say missing"
    ssh_has 'systemctl is-active camerabridged' 'active' && ok "the engine runs without its archive drive" || no "the engine is not running without its archive drive"
    stop_vm
    fresh_vars
    start_vm yes "$work/disk.raw" "$work/arch.raw"
    wait_http "$boot_timeout" && wait_ssh || { no "the box did not come up with its archive drive back"; dump_serial; exit 1; }
    [ "$(ssh_run 'findmnt -no SOURCE /var/lib/camera-bridge/archive')" = /dev/vdb1 ] && ok "the archive drive is back in place when plugged in again" || no "the archive drive was not mounted again"
    [ "$(ssh_run 'cat /var/lib/camera-bridge/archive/probe')" = on-the-archive ] && ok "what was written to the archive is still there" || no "the archive's probe file is gone"
    ssh_run 'cb-recording-drive --archive --forget 2>&1' | tail -2 | sed 's/^/        /' || true
    [ -z "$(ssh_run 'findmnt -no SOURCE /var/lib/camera-bridge/archive')" ] && ok "forgetting the archive drive unmounts it" || no "the archive drive is still mounted after forgetting it"
    ssh_has 'cat /run/camera-bridge/status/archive-drive.json' '"none"' && ok "the archive status says none" || no "the archive status does not say none"
    ssh_run 'cb-recording-drive --archive --device /dev/vdb --keep 2>&1' | tail -2 | sed 's/^/        /' || true
    [ "$(ssh_run 'cat /var/lib/camera-bridge/archive/probe')" = on-the-archive ] && ok "an archive drive is taken back as it is (--keep)" || no "--keep did not bring the archive drive back"
    ssh_run 'cb-recording-drive --archive --forget' >/dev/null 2>&1 || true
    # The tests after this one expect the box running from its own disk alone, as before.
    stop_vm
    fresh_vars
    start_vm yes "$work/disk.raw"
    wait_http "$boot_timeout" && wait_ssh || { no "the box did not come back after the recording drive test"; dump_serial; exit 1; }
fi

if selected installer; then
    echo "==> installer: copy the running system to a second (virtual) disk"
    ssh_run 'echo copied-by-installer > /var/lib/camera-bridge/testfile; sync'
    stop_vm
    qemu-img create -f raw "$work/target.raw" 14G >/dev/null
    start_vm yes "$work/disk.raw" "$work/target.raw"
    wait_http "$boot_timeout" && wait_ssh || { no "VM with two disks did not come up"; dump_serial; exit 1; }
    ssh_run 'cb-install-to-disk --list' | sed 's/^/        /'
    ssh_has 'cb-install-to-disk --list --json' '"eligible": *true' && ok "installer lists an eligible disk" || no "no eligible disk listed"
    out=$(ssh_run 'cb-install-to-disk --device /dev/vda --dry-run 2>&1' || true)
    case $out in *"running from"*) ok "installer refuses the boot disk" ;; *) no "installer did not refuse the boot disk: $out" ;; esac
    out=$(ssh_run 'cb-install-to-disk --device /dev/vda1 --dry-run 2>&1' || true)
    case $out in *"not a supported"*) ok "installer refuses a partition" ;; *) no "installer accepted a partition: $out" ;; esac
    before=$(ssh_run 'sfdisk -d /dev/vdb 2>&1 | sha256sum' || true)
    out=$(ssh_run 'cb-install-to-disk --device /dev/vdb --dry-run 2>&1' || true)
    case $out in *"DRY RUN"*) ok "dry run prints the plan" ;; *) no "dry run failed: $out" ;; esac
    [ "$(ssh_run 'sfdisk -d /dev/vdb 2>&1 | sha256sum')" = "$before" ] && ok "dry run wrote nothing" || no "dry run changed the disk!"
    out=$(ssh_run 'cb-install-to-disk --device /dev/vdb --confirm "yes please" 2>&1' || true)
    case $out in *"does not match"*) ok "wrong confirmation phrase is refused" ;; *) no "wrong phrase was not refused: $out" ;; esac
    [ "$(ssh_run 'sfdisk -d /dev/vdb 2>&1 | sha256sum')" = "$before" ] && ok "refused install wrote nothing" || no "refused install changed the disk!"
    out=$(ssh_run 'cb-install-to-disk --device /dev/vdb </dev/null 2>&1' || true)
    case $out in *"no confirmation given"*) ok "no terminal and no --confirm: refused" ;; *) no "install without confirmation was not refused: $out" ;; esac
    echo "  (installing for real; this copies 2.5 GB, takes a few minutes)"
    if ssh_run 'cb-install-to-disk --device /dev/vdb --copy-data --confirm "ERASE ALL DATA ON vdb" 2>&1' | tail -5 | sed 's/^/        /'; then :; fi
    ssh_run 'lsblk -nro NAME,SIZE,PARTLABEL /dev/vdb' | sed 's/^/        /'
    [ "$(ssh_run 'lsblk -nro PARTLABEL /dev/vdb | grep -c .')" -eq 4 ] && ok "target disk has the 4-partition layout" || no "target disk layout wrong"
    ssh_has 'journalctl -t cb-install-to-disk --no-pager' 'could not add a firmware boot entry' && no "the firmware boot entry could not be created" || ok "firmware boot entry was created for the new disk"
    ssh_has 'cat /run/camera-bridge/status/install-to-disk.json' '"ok"' && ok "installer reports success" || no "installer status is not ok"
    stop_vm
fi

if selected install-boot; then
    echo "==> boot from the installed disk alone"
    if [ -f "$work/target.raw" ]; then
        fresh_vars
        start_vm yes "$work/target.raw"
        if wait_http "$boot_timeout" && wait_ssh; then
            ok "the installed disk boots by itself (fallback boot path)"
            [ "$(ssh_run 'cat /var/lib/camera-bridge/testfile')" = copied-by-installer ] && ok "data was copied to the new disk" || no "copied data missing on the new disk"
            ssh_run 'findmnt -no SOURCE /srv' | sed 's/^/        data from: /'
            [ "$(ssh_run 'lsblk -bnro SIZE,PARTLABEL /dev/vda | awk "\$2==\"cb-data\"{print \$1}"')" -gt $((4 * 1024 * 1024 * 1024)) ] && ok "data partition fills the new disk" || no "data partition did not grow on the new disk"
        else
            no "installed disk did not boot"; dump_serial
        fi
        stop_vm
    else
        no "install-boot needs the installer test to run first"
    fi
fi

if selected update; then
    echo "==> A/B update from a fake GitHub (and automatic rollback)"
    if [ -z "$update_dir" ] || [ ! -d "$update_dir" ]; then
        no "--update-dir DIR is required for the update test"
    else
        run_update_test
    fi
fi

echo
if [ "$aging_untested" -eq 1 ]; then
    untested="nvr-archive did not test that expired recordings are deleted: the box's age rule waited throughout this run (its clock was not known to be right, or had jumped forward; see wait-oldest above), so it checked that the box kept them instead"
    echo "NOTE: $untested"
    [ "${GITHUB_ACTIONS:-}" != true ] || echo "::notice::$untested"
fi
echo "RESULT: $pass passed, $failed failed"
[ "$failed" -eq 0 ]
