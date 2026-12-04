# Building and testing Camera Bridge OS

Everything for the operating system image lives in `linux/os/` (and `.github/workflows/os-image.yml`). The image is built from Debian 13 "trixie" with [mkosi](https://github.com/systemd/mkosi); the engine daemon `camerabridged` is built as a static Swift binary and copied in, and so is the go2rtc streaming helper, built with Go from a pinned commit.

## Quick start

Needs only Docker (Docker Desktop, OrbStack, or `docker.io` on Linux). Roughly 20 GB of free disk space for caches.

```
linux/os/build.sh --version 0.1 --stub-daemon        # OS only, with a tiny stand-in for the daemon (for testing the OS)
linux/os/build.sh --version 0.1                      # also builds camerabridged with Swift in a container
linux/os/build.sh --version 0.1 --arch arm64         # arm64 (development target; native on Apple Silicon)
```

Results are in `linux/os/out/`:

```
camera-bridge-os-0.1-amd64.img.xz          the disk image to flash
camera-bridge-os-0.1-amd64.img.xz.sha256
camera-bridge-os-0.1-amd64.img.xz.sig      minisign signature (only if a signing key was given)
SHA256SUMS, SHA256SUMS.sig                 signed list over all files (what the in-system updater verifies)
cb-os_0.1_amd64.efi                        unified kernel image (update artifact)
cb-os_0.1_amd64_root.raw.zst               root file system image (update artifact)
```

Build the architecture of the machine you are on. On Linux x86-64 (and in GitHub Actions) that is amd64. On an Apple Silicon Mac only `--arch arm64` works: mkosi needs the `mount_setattr()` system call, which Docker's x86 emulation (Rosetta) does not implement; `build.sh` stops with an explanation if you ask for amd64 there. This was tried and fails.

When you are done, `linux/os/build.sh --clean` removes the Docker volumes (`cb-os-*`) and builder images this created.

## How it fits together

| Path | What |
|---|---|
| `linux/os/Dockerfile.builder` | the build container (Debian 13 with the same mkosi / systemd the image uses) |
| `linux/os/build.sh` | host side: builds the daemon (`swift build -c release --static-swift-stdlib --build-system native` in the `swift:6.4.0-noble` image (pinned: 6.4.1 made the daemon use ~70% more CPU) plus the Avahi, curl and libxml2 development packages), starts the builder container |
| `linux/os/fetch-go2rtc.sh` | host side, run by `build.sh`: builds the go2rtc helper (below) into `build/os-helpers/<arch>/` |
| `linux/os/build-helpers.sh` | host side, run by `build.sh`: builds our own helpers `wyze-lake` and `eufy-bridge` from `linux/helpers/` (below) into the same folder |
| `linux/helpers/wyze-lake/`, `linux/helpers/eufy-bridge/` | the helpers' sources, each with its own `build.sh`, `pins.env` and tests |
| `linux/os/build-image.sh` | inside the container: stages files, runs mkosi, cuts the update artifacts, compresses, hashes, signs |
| `linux/os/build-boot-fallback.sh` | builds `camera-bridge-boot-fallback`, a small package of our own that only the initrd installs: the unit that restarts a box stopped in emergency or rescue mode after 30 seconds. `build-image.sh` runs it and gives mkosi the folder as `--package-directory`, which mkosi turns into a package repository with `reprepro` (installed in the builder image, `linux/os/Dockerfile.builder`) |
| `linux/os/paths.env` | **where the daemon, the web UI and the helpers live in the image** (`CB_DAEMON`, `CB_WEB_ROOT`, `CB_HELPERS_DIR`); `units/camerabridged.service.in` is rendered with these |
| `linux/os/mkosi.conf`, `mkosi.conf.d/` | the image definition (packages, boot loader, kernel command line) |
| `linux/os/repart/image/` | partition layout used when building (`@VERSION@` becomes the root slot's label) |
| `linux/os/mkosi.extra/` | files copied into the image: units, scripts, firewall, sysctl, network, `usr/lib/repart.d` (first-boot growth), `usr/lib/sysupdate.d` (A/B update definitions) |
| `linux/os/mkosi.postinst.chroot`, `mkosi.finalize` | enables units, masks what must not run, os-release |
| `linux/os/stub/` | test-only stand-in daemons (`--stub-daemon`, `--stub-broken`) |
| `linux/os/test-static.sh`, `test-vm.sh` | the tests below |
| `linux/os/README.md` | the contract between the OS and the daemon (environment variables, request files) |

The daemon is installed to `/usr/bin/camerabridged` and the web UI (`linux/web/`, if present) to `/usr/share/camera-bridge/web`; change both in `paths.env` only.

### The go2rtc helper

The engine starts [go2rtc](https://github.com/AlexxIT/go2rtc) (MIT) for the cameras it cannot reach itself (Wyze's own protocol, Ring, Nest, Tuya). The image has it at `/usr/lib/camera-bridge/helpers/go2rtc` (`CB_HELPERS_DIR`, one of the folders `PlatformLinux`'s `ProcessHelperLauncher` searches), `0755 root:root`, with its licence at `/usr/share/doc/go2rtc/copyright`.

`linux/os/fetch-go2rtc.sh --arch amd64|arm64` builds it; `build.sh` runs it before the image and mounts the result into the builder container (`build-image.sh --helpers`; `--release` refuses to build without it). It is built from a pinned commit of go2rtc's master (`GO2RTC_COMMIT`, at present `c245815e75e2`, which reports `1.9.14+dev.c245815`), not the v1.9.14 release binary, because the native Wyze source (`pkg/tutk`, `pkg/wyze`) was fixed after that release. The script:

* fetches exactly that commit with git (and checks `git rev-parse HEAD`), downloads the Go modules and checks them against `go.sum` (`go mod verify`);
* builds in the official Go image pinned by digest (`golang:1.27.4-bookworm@sha256:4fa7c968…`), running on the machine's own architecture and cross-compiling with `GOARCH`, so there is no emulation on an Apple Silicon Mac: `CGO_ENABLED=0 go build -trimpath -buildvcs=true -ldflags "-s -w -buildid="`;
* accepts the binary only if its SHA-256 equals the one pinned for that architecture (and the same for the `LICENSE` file). The build is reproducible: the same bytes on every build on an Apple Silicon Mac; the x86-64 checksum was made there too and is checked again by the first image build in CI. A mismatch installs nothing.

The result is kept in `build/os-helpers/<arch>/` (`go2rtc`, `go2rtc.LICENSE`, `go2rtc.version`); a later build that finds a file with the pinned checksum reuses it. The Go caches are in the Docker volume `cb-os-go` (removed by `build.sh --clean`). The first build takes about a minute; the binary is about 19 MB for amd64 (18 MB for arm64), stripped, not UPX-packed. `--verify` checks the kept file without building, and `--test` also runs go2rtc's own tests and `go vet` of `pkg/tutk`, `pkg/wyze` and `internal/wyze` (only `pkg/tutk` has tests; they pass at the pinned commit).

### Our own helpers: wyze-lake and eufy-bridge

Two more helper programs are Camera Bridge's own and live in this repository; the daemon finds them by name in the same folder:

| Helper | Source | In the image | What |
|---|---|---|---|
| `wyze-lake` | `linux/helpers/wyze-lake/` (Go, MIT) | `/usr/lib/camera-bridge/helpers/wyze-lake` (static, about 10 MB) | Wyze cameras that stream only through Wyze's cloud (Cam Pan v4) |
| `eufy-bridge` | `linux/helpers/eufy-bridge/` (Node.js, the eufy SDK) | the folder `/usr/lib/camera-bridge/helpers/eufy/` (`node`, `eufy-bridge.js`, `package.json`, `LICENSES/`, `VERSION`; about 124 MiB, nearly all of it the Node.js binary) and the launcher `/usr/lib/camera-bridge/helpers/eufy-bridge` | the Eufy account and its cameras; amd64 images only |

`linux/os/build-helpers.sh --arch amd64|arm64` builds both; `build.sh` runs it right after `fetch-go2rtc.sh` and both write to `build/os-helpers/<arch>/`, which `build-image.sh --helpers` installs (`root:root`, programs `0755`, the rest `0644`; `--release` refuses an image without them). Each helper is built by its own `build.sh` in Docker:

* `wyze-lake/build.sh`: the official Go image pinned by digest (`pins.env`), `go mod verify`, `go vet`, `go test`, then `CGO_ENABLED=0 go build -trimpath -buildvcs=false -ldflags "-s -w -buildid= -X main.version=…"`, cross-compiled like go2rtc (the same bytes on a Mac and on x86-64). `FULL_TESTS=1` installs ffmpeg in the container first so the tests that need it run too.
* `eufy-bridge/build.sh`: the Node image pinned by digest, `npm ci` from the lockfile, the SDK version checked against `pins.env`, the tests, an esbuild bundle, and the official Node.js linux-x64 binary, accepted only with the pinned SHA-256 of its tarball (and the release's `SHASUMS256.txt`) and of the binary itself. It is not stripped, so it stays byte-identical to nodejs.org's (stripping would save about 17 MB). `test/integration/run.sh build/os-helpers/amd64` runs the helper from that folder exactly as the image lays it out, as an unprivileged user on a read-only root file system.

`build-helpers.sh` writes a stamp next to each result (`wyze-lake.version`, `eufy-bridge.version`: version, a SHA-256 over the helper's source files, the toolchain, the result's SHA-256) and rebuilds only when the sources or pins changed or the files no longer match the stamp; `--verify` only checks. `build-image.sh` checks the binaries against the stamps again, and after the image is made, that they are in it, root-owned and `0755`, and that the image's `node` is the verified one; it also prints how full the root slot is. The eufy helper writes nothing outside its state folder under the daemon's data directory (`CB_EUFY_STATE_DIR`; the daemon sets `HOME` to it too), so the read-only `/usr` is fine. To update Node.js or the SDK, change `pins.env` (and `package-lock.json`), rebuild, and update `docs/third-party/eufy-bridge.md`, `NOTICE`, `THIRD_PARTY_LICENSES.md` and `docs/linux/LICENSES.md`; for wyze-lake's Go modules, `docs/third-party/wyze-lake.md` and its `NOTICE` and `LICENSES/`.

To move to another go2rtc commit: change `GO2RTC_COMMIT` and `GO2RTC_VERSION` in the script, run it (it prints the new checksum on the mismatch), build on a second machine of the other architecture and compare, set the checksums, run with `--test`, and update `docs/third-party/go2rtc.md`, `NOTICE`, `THIRD_PARTY_LICENSES.md`, `docs/linux/LICENSES.md` and `linux/os/SOURCE-OFFER.txt.in`. The macOS app's go2rtc is separate (`Tools/fetch-go2rtc.sh`, the v1.9.14 release).

## Release signing

Updates are verified inside the running system with [minisign](https://jedisct1.github.io/minisign/), using a public key baked into the image. The repository contains only a placeholder public key (`linux/os/mkosi.extra/usr/share/camera-bridge/update-key.pub`); an image built with the placeholder refuses to update, and `--release` refuses to build with it.

One-time setup, on a trusted machine (not in CI):

```
minisign -G -p camera-bridge-os.pub -s camera-bridge-os.key      # choose a password, or add -W for none
```

1. Commit the **public** key as `linux/os/mkosi.extra/usr/share/camera-bridge/update-key.pub` (two lines).
2. Store the **secret** key file's content in the GitHub repository secret `MINISIGN_SECRET_KEY` (and its password, if any, in `MINISIGN_PASSWORD`). Keep an offline backup of the secret key. If it is lost, no existing box can be updated again (they would need a reflash); if it leaks, anyone can ship an update to every box.
3. Tag `os-v0.1` and push the tag. The workflow builds, signs, boot-tests and publishes the release.

Local signed build: `MINISIGN_SECRET_KEY="$(cat camera-bridge-os.key)" MINISIGN_PASSWORD=... linux/os/build.sh --version 0.1 --release`. The key is passed to the container through the environment and is never written to `out/` or printed.

Verify a release by hand: `minisign -V -p camera-bridge-os.pub -m SHA256SUMS -x SHA256SUMS.sig && sha256sum -c SHA256SUMS`.

## The GitHub Actions workflow

`.github/workflows/os-image.yml`: on tags `os-v*` and manual dispatch it runs the static checks (and the offline self-test of the NVR test client), builds the amd64 image, boots it in QEMU (with KVM when the runner has it), and on tags creates the release `os-v<version>` with the `.img.xz`, `.sha256`, `.sig`, `SHA256SUMS(.sig)` and the two update files. Action versions are pinned by commit SHA (read from the GitHub API for `actions/checkout` v4.2.2, `actions/upload-artifact` v4.6.2, `actions/download-artifact` v4.3.0); the release is created with the preinstalled `gh` CLI, so no third-party action is used.

The workflow has run on GitHub since 2026-10-09. On the standard Ubuntu 24.04 runners `/dev/kvm` is available; the build job (camerabridged with Swift, then the image) takes 14 to 21 minutes (14 for the run of 2026-10-10, 21 and 21 for the two runs of 2026-10-11) and the original boot test (boot, ssh-off, system, persist, requests, factory-reset, installer, install-boot: 61 checks) about 3 minutes. With the three nvr tests (32 GB disk, up to 4 CPUs) the whole boot test takes about 10 minutes.

Betas (versions before 1.0) are one product, "Camera Bridge OS beta". Each still gets its own build number and tag (`os-v0.1.109`, `os-v0.1.110`, ...), because boxes, signatures and bug reports need it. A beta goes out whenever it is ready, several a day if need be. Every OS release is created with `--latest=false`, so "Latest" stays with the Mac app's newest `v*` release (the site's "Download for Mac" opens `releases/latest`). After a beta is published and checked, the last step runs `linux/os/prune-betas.sh`: it keeps the newest two betas and removes older beta releases (their git tags stay). Before a release goes, its `camera-bridge-os-<version>-packages.txt` and `SOURCE-OFFER.txt` are copied to the release `os-sources` (as `camera-bridge-os-<version>-packages.txt` and `camera-bridge-os-<version>-SOURCE-OFFER.txt`) and checked there, because each image's source offer promises them for three years. A beta with no package list on it (`os-v0.1`) stays listed until its list is put in `os-sources` by hand. The step is a dry run until the repository variable `PRUNE_OS_BETAS` is `on` (Settings > Secrets and variables > Actions > Variables). Before turning it on: deploy the website that links the newest beta by itself, then run `linux/os/prune-betas.sh --repo coalsi/camera-bridge --dry-run` and read the list. From 1.0 on, releases are normal numbered full releases and are never removed.

A build for testing that publishes nothing: run the workflow by hand (Actions > Camera Bridge OS image > Run workflow, or `gh workflow run os-image.yml -R OWNER/REPO -f version=0.1.90 -f stub_daemon=false`). The version is digits and dots; a manual run never creates a release, it keeps the files as the artifact `camera-bridge-os-<version>-amd64` for 14 days (`gh run download RUN_ID -n camera-bridge-os-0.1.90-amd64`). The input `smoke_tests` picks tests of the list below (empty: all). A failed boot test uploads the serial log, the QEMU log and the NVR diagnostics as the artifact `smoke-logs-<version>` for 7 days.

## Tests

### Static checks (no VM, about a minute)

```
linux/os/test-static.sh
```

Runs in a throw-away Debian 13 container: `bash -n` and `shellcheck` on every script, the go2rtc pins (a full commit hash, a version, the Go image by digest, 64-hex checksums for amd64, arm64 and the licence; `CB_HELPERS_DIR` is a folder the engine searches), the pins of `wyze-lake` and `eufy-bridge` (toolchain images by digest, Node.js version and SHA-256s, the SDK commit and the lockfile's SDK version) and that they carry the names the daemon looks for, `nft -c -f` on the firewall, `systemd-analyze verify` on every unit, `systemd-sysusers`/`systemd-tmpfiles`/`systemd-repart --dry-run` on the definitions, `mkosi summary` for amd64 and arm64, and the installer's argument checks.

### Boot test in QEMU

```
linux/os/test-vm.sh --image linux/os/out/camera-bridge-os-0.1-arm64.img.xz
```

Needs `qemu-system-*`, UEFI firmware (Linux: `ovmf`, `qemu-efi-aarch64`; macOS: Homebrew `qemu` ships it), `ssh`, `curl`. It uses KVM on Linux, HVF for arm64 on Apple Silicon, and plain emulation otherwise (slow: the wait limit rises to 30 minutes). It never touches a real disk; all disks are files in a scratch folder. What it does:

0. Before the first boot the script starts a stand-in for the Camera Bridge website on this computer (`127.0.0.1:18091`, Python's standard library), and every boot gets the systemd credential `cb.test.website` with its address as the box sees it (`http://10.0.2.2:18091`, through SMBIOS and fw_cfg). The box's secure address and Away from home call the stand-in, and the certificate job asks its ACME directory, which answers 503: a test box never registers at www.camera-bridge.app, never gets a DNS record there and never asks Let's Encrypt for a certificate (before 2026-11-13 every run did, see `linux/os/README.md`). Every call is a line of JSON in `website.log` in the scratch folder.
1. First boot of the 16 GB virtual disk without an SSH credential: the web UI answers, SSH is off.
2. Second boot with an SSH key given as a systemd credential (`cb.ssh.authorized_keys` through SMBIOS/fw_cfg), then the checks: root read-only, volatile `/var`, 4 partitions with the data partition grown, hostname, firewall default-deny, port 80, daemon user, avahi announcing `camera-bridge.local`, DHCP, zram swap and no other swap, boot entry blessed, secrets key, no failed units.
2b. `daemon` (the workflow runs it; only with an image that has the real `camerabridged`, skipped for `--stub-daemon`): the service is `Type=notify` and active with the 30 s watchdog armed, never restarted, still the same process 45 s later (so `WATCHDOG=1` arrives), it listens on port 80 and found the request folder from the `CAMERABRIDGE_*` variables, `GET /api/v1/status` answers without sign-in, the web UI is served, the boot health check passes, the OS-made secrets key is left alone, and through the web API (first-run setup, then `POST /api/v1/system/update` and `/system/auto-update`) the requests reach the root helper and come back with its status. An Apple TV is paired the way the app does it (a code from the open route, typed by the signed-in owner, the key collected once), reads `GET /api/v1/viewer` with its key alone, is refused on `GET /api/v1/settings` and with the key in the address, and is refused again once removed; and avahi (asked with `busctl`: the image has no avahi-utils) resolves `_camera-bridge._tcp` on port 80 with the same identity, `name`, `v` and `api=1`. The secure address used the stand-in website (`website_checks`): the daemon names it in its log, the page reports the stand-in's name (`vmtest1.box.camera-bridge.app`) and the box's address, the page's Try again makes the certificate job ask the stand-in's ACME directory and fail (`tls.json` failed, no certificate, `cb-tls` names the stand-in and never letsencrypt.org, and lego's only account folder is the stand-in's, so no try since the first boot reached Let's Encrypt), and the stand-in's log holds register with a public key, then the address signed with the name it gave, timestamps rising. The sandbox must not produce permission errors in the daemon's log.
2c. `rescue`: the box is put in rescue mode and must restart by itself after 30 seconds (the boot id changes), so boot counting can go back to the previous version. (In the script it runs after `persist`.)
3. Reboot persistence (data, secrets key, persistent journal). (In the script this test runs before `daemon`.)
3b. The NVR (recording to the data partition, see "The nvr tests" below): `nvr`, `nvr-archive`, `nvr-faults`. They need the real daemon and a disk of 32 GB (`--disk-size`, the default): recording keeps 8 GiB of the data partition free for updates and the size cap is the partition minus twice that, so the 16 GB disk that older versions of this script used cannot hold recordings.
4. The request channel from the daemon user: accepted names run, unknown names / symlinks / non-JSON are discarded, the daemon user cannot write the system folder or read the SSH folder.
5. Factory reset through the marker file on the boot partition. Recordings are erased with the settings: the test counts them before and after.
6. The installer on a second virtual disk: `--list`, refusal of the boot disk and of a partition, `--dry-run` writes nothing, wrong phrase and missing confirmation write nothing, real install with `--copy-data`; then the installed disk alone is booted and the copied data checked.

### The nvr tests

`nvr`, `nvr-archive` and `nvr-faults` of `linux/os/test-vm.sh` need an image with the real daemon (they skip themselves on `--stub-daemon`). Their web client is `linux/os/test-nvr.py` (Python 3, standard library only). The client prints `ok` and `FAIL` lines, the script counts them; the box side is bash, tar, ffmpeg, jq and fallocate. The image does have `/usr/bin/python3` (3.13): Debian's `systemd-ukify`, which `mkosi.conf` lists, depends on it, and no package of ours asks for it. The box-side scripts do not rely on that; the one place that uses it is the burst of the `nvr` test when it runs inside the box (below), and that says so, as a FAIL, if the box has no python3.

* `nvr`: the first Record prompt (409 `folder_required`, then the one location, then Record on); the demo camera records; the recordings folder is made by the daemon (camerabridge, mode 700, on the data partition, one folder named after the camera's ID, files 0600); a fragment list, a fragment, the init segment and a key picture are fetched from the host and checked against the contract (video only, no `prft`, `Cache-Control: no-store`, the pinned Content-Security-Policy), and the box's own `ffmpeg` decodes what was served; Record sound (the file keeps its sound, the served segments do not); 401 without a session, CSRF and origin checks, `HEAD` on media is 405, bad input is 400, 404 or 410; 40 simultaneous requests are answered or refused with `429 busy` while `/api/v1/health` stays fast; the unit's hardening is unchanged and the daemon's log has no permission errors, no secret and no line per request. When `linux/web-dev/conformance.mjs` exists and the host has Node 22 or newer, that contract checker (with all its groups) runs against the box as well.
  * **Where the burst and the checker run.** The only way `test-vm.sh` reaches the box is QEMU's user-mode port forwarding, and on a macOS host that resets connections which arrive together: measured on the arm64 image, 40 `/api/v1/health` requests at once lose 12 to 16, two at once lose one, 300 one after the other lose none, and the same 40 from inside the box all answer. So `--burst-from guest` (the default on macOS) runs the burst inside the box over ssh: the same `test-nvr.py`, copied with the run's session into the box's `/tmp` for the length of the phase, run by the box's python3 against its own loopback address. `--burst-from host` (the default on Linux, so on a KVM runner the burst runs from the host, as the CI list assumes) sends the 40 requests from the computer that runs the script. On the KVM runner it ran from the host and all 40 requests were answered (run of 2026-10-11); if a runner's forwarding ever resets too, the burst fails with "no answer at all" and the sentence that names `--burst-from guest`; nothing is retried and nothing is lowered (still 40 requests, still 200 or `429 busy`, still `/api/v1/health` under 2 s). `conformance.mjs` asks one thing at a time, which the forward carries, except its own burst of 40: with `--burst-from guest` it runs with `--no-burst` (it reports that group as skipped, and the burst above is the one that counts), with `--burst-from host` with all its groups.
* `nvr-archive`: a seeded archive of `--seed-files` recordings (default 2000; hard links of one real fragment, each with its own sidecar, spread over 5 days) plus three that are 9 days old, one that is 10 days old, a foreign file and a link named like a recording, and a real recording cut in the middle of a fragment with its sidecar removed (what a power cut leaves). The daemon is restarted: it must say READY no later than 15 s after the time it needs with the small archive of the same run, `/api/v1/health` must answer while the archive loads, the archive routes answer `503 archive_unavailable` until it is ready, the torn recording is cut back to its last whole fragment with a new sidecar and the bytes kept unchanged, retention removes the old recordings (and the day folder that became empty) and nothing else, and a sample of the seeds is read back through the API byte for byte. Then a clean reboot: everything closed before is still there and Record is still on.
  * **The clock rule and the old recordings.** "Keep for" deletes nothing for its age until the box knows its clock is right (the kernel says the clock is synchronized, or the box has been up a day), nor for a day after its clock jumps forward. In the VM only chrony can make the clock synchronized, by reaching a time server on the internet through QEMU's user network, which a runner or a computer offline may not allow. So the test first waits up to 90 s for chrony (`chronyc waitsync`). When chrony is synchronized and the box is not waiting out a jump, or `GET nvr/storage` says the age rule runs (`ageRulePause` null), the old recordings must go within 150 s, as above. Otherwise, without synchronization or during the day after a jump (`ageRulePause.reason` `clockJumped`, which keeps them whatever chrony says), the test checks the opposite: after the same 150 s all four are still there, through the API and on the disk, while the box still says why it waits (`ageRulePause`), and the log says that aging itself was not tested (a `NOTE:` line above the result; on GitHub also a notice). The checks after it accept the old recordings either kept or, once the box says its age rule runs, gone. They are counted again right before the reboot, so that a box that learns its clock late and deletes them is checked in that boot; after the reboot, where its age rule waits again until it sees chrony synchronized, `persisted` then expects the catalog at the oldest seed. Whenever the test takes the box's word that its age rule runs although chrony was not seen synchronized, it asks chrony again (`ask-chrony`, `chronyc waitsync 1` over ssh) and fails when chrony is still not synchronized and the box has been up less than a day. A box that deletes them while it says its age rule waits fails, and so does one that goes on saying its clock is not synchronized when chrony says it is.
* `nvr-faults`: the data partition is filled with `fallocate` to 3 GiB above the floor (the notice "Recording Storage Almost Full"), then below it (recording pauses, the notice "Recording Can't Continue", nothing is deleted), then freed (recording resumes, the notice goes). Then the power is cut (QEMU is killed) while the camera records: the box starts, the daemon starts once, the recording that was open has a valid sidecar again, recording resumes and the archive is served. The phases that wait for "6 s of recording" or ask for a time "3 s before the newest" look at the newest recording file itself (its end and the time N seconds before it must be in the same file), not at the span from the oldest recording to the newest: after a power cut that span is the whole run, with a gap before the file the recorder has just opened, and a time 3 s before its end lies in the gap while the file is shorter than that.

Everything the tests do on the box is in `/var/lib/camera-bridge` (the recordings and a staging folder that is removed) and `/srv/system/nvr-ballast` (removed); the disk is a file under `--work`.

Offline, in under a minute and without a VM, `python3 -I linux/os/test-nvr.py selftest` checks the client against the golden bytes of the sidecar format, runs the two box-side scripts on a local folder and runs every phase against a small stand-in for the box (and breaks the stand-in in six ways to see that the phases notice: `HEAD` answered, no CSP, no `no-store`, a `prft` left in a segment, connections reset when two arrive together, a changed seed; a seventh case grows a short new recording after a long archive to check that the phases wait for it). For the clock rule the stand-in keeps the old recordings while it says its age rule waits, and the phases pass; it deletes them while it says it waits, goes on waiting when chrony is synchronized, says its age rule runs and keeps them, or says its age rule runs while chrony (a stand-in `ask-chrony`) is not synchronized and it has been up 10 minutes, and they fail; it learns its clock during the wait, or after it and before the reboot, and deletes them, or has been up a day, and they pass. The workflow runs it with the static checks.

To run the tests on a Mac without CI: build the arm64 image with the real daemon (`linux/os/build.sh --version 0.1.90 --arch arm64 --out OUT`, which needs the Swift build in Docker and several GB of cache; `build.sh --clean` removes it) and run `linux/os/test-vm.sh --image OUT/camera-bridge-os-0.1.90-arm64.img.xz --arch arm64 --tests nvr,nvr-archive,nvr-faults --cpus 4 --work SCRATCH --keep`. Add `--seed-files 100` while iterating. On a Mac the burst runs inside the box (`--burst-from guest` is the default there). The amd64 image can only be built and booted by the workflow.

### Update and rollback test

Build three versions with the **same test key**, and tell the test where the newer ones are:

```
minisign -G -W -p test.pub -s test.key
export MINISIGN_SECRET_KEY="$(cat test.key)"
linux/os/build.sh --arch arm64 --stub-daemon --pubkey test.pub --version 0.1 --out out-0.1
linux/os/build.sh --arch arm64 --stub-daemon --pubkey test.pub --version 0.2 --out out-0.2
linux/os/build.sh --arch arm64 --stub-broken --pubkey test.pub --version 0.3 --out out-0.3
linux/os/test-vm.sh --image out-0.1/camera-bridge-os-0.1-arm64.img.xz --tests update \
    --update-dir out-0.2 --broken-dir out-0.3
```

The test serves the releases from a local stand-in for the GitHub API (the same JSON: `tag_name`, `assets[].browser_download_url`) and checks: the update is found; a corrupted signature and a corrupted kernel image are both refused with nothing written to the boot partition or the idle slot; the good update is installed with 3 tries; the next boot runs the new version and blesses it; installing the broken 0.3 (a daemon that exits at once) leads to three boots of 0.3 and then an automatic return to 0.2.

## What has been verified, and what has not

Verified by running it (macOS host, Docker/OrbStack for the builds, QEMU 11 with HVF for the VM):

* Static checks pass (`linux/os/test-static.sh`).
* The **arm64** image builds with `build.sh`/`build-image.sh` and boots in a UEFI VM; all VM tests above pass, including the A/B update, the refusal of tampered updates and the automatic rollback.

Verified by the GitHub Actions workflow (Ubuntu 24.04 runners with KVM):

* The **amd64** image builds with the real `camerabridged` (Swift 6.4, static standard library) and boots in QEMU with UEFI; the original list of tests passes (61 checks, run of 2026-10-10).
* The default list with the daemon and the three nvr tests passes on a KVM runner: `RESULT: 220 passed, 0 failed` (image 0.1.92 built from the NVR tree, manual run of 2026-10-11, boot test 7 minutes), with `systemd-analyze security camerabridged` at 1.9 ("OK") and the unit's properties unchanged.

Not verified here:

* **Booting on real hardware**, USB boot on actual mini PCs, UEFI quirks, hardware video encoding (VA-API), firmware loading, the hardware watchdog, power-loss behaviour.
* **The amd64 image on real hardware.** The workflow builds it and boots it in a virtual machine; the Apple Silicon development Mac cannot build it (see above). The configuration is the same as arm64 except for the kernel and driver packages (`linux-image-amd64`, `intel-media-va-driver`) and the serial console device.
* **A complete passing run of the nvr tests on the local arm64 image.** They were run on a local arm64 image (a macOS host, HVF); the failures that were in the checks and not in the box (the fetch after a power cut that asked for a time in a gap, the burst and the checker reset by the port forward) are fixed above; the other failures of that run were in the daemon, not in the checks, and are not described here. A complete green run on this arm64 image is not recorded here; the first complete green run is the one on the KVM runner (below).
* **A real recording camera.** The nvr tests record the demo camera's test pattern (1080p, software H.264) in a virtual machine. They say nothing about a real camera's keyframe interval, bitrate or codec, about a USB disk, or about the speed of the box's own storage.
* A release downloaded from GitHub by the updater (the API stand-in is used instead).
* Secure Boot is not supported by design.

## Disk space and cleanup

A build uses several GB in Docker volumes (`cb-os-work`: the mkosi cache and image, `cb-os-swift-<arch>`: Swift build cache, `cb-os-go`: Go module and build cache for go2rtc and wyze-lake). `linux/os/build.sh --clean` removes them. The VM test uses a few GB in its scratch folder, deleted at the end unless `--keep`.
