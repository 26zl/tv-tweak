# TV Tweak

[![ci](https://github.com/26zl/tv-tweak/actions/workflows/ci.yml/badge.svg)](https://github.com/26zl/tv-tweak/actions/workflows/ci.yml)
[![license: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Debloat and tune Fire TV and Google TV devices over ADB, without root. `restore` undoes what the
tool changed, and the packages that playback and DRM depend on are never touched. One generic POSIX
`sh` script; everything that depends on the device lives in a profile directory under `devices/`.

| Profile | Device | Verified on |
| --- | --- | --- |
| [`firetv-stick-4k-max-2023`](devices/firetv-stick-4k-max-2023/README.md) | Amazon Fire TV Stick 4K Max (`karat` / `AFTKRT`) | Fire OS 8.1.8.0 |
| [`sharp-4k-googletv`](devices/sharp-4k-googletv/README.md) | Sharp 4K UHDTV (MediaTek MT9676 / `maniatika`) | Google TV, Android 14 |

Every package list was taken from `pm list packages` on the device it names. Generic Android TV
lists are how Widevine gets broken: `com.amazon.firebat` looks like a service worth killing and is
the Prime Video app; `com.mediatek.tv.oneworld.tvcenter` looks like bloat and is the HDMI input
switcher. The logic is `pm disable-user` in a loop — the value is the curated list.

## Setup

```sh
git clone https://github.com/26zl/tv-tweak.git && cd tv-tweak
./tweak.sh --version
git pull          # later, to update; git log says what changed
```

Needs `adb` and `curl` on the host, and ADB debugging on the device — each profile's README has
the steps. Android Studio installs `platform-tools` without putting it on `PATH`, so the standard
SDK locations are checked as a fallback; set `ADB=/path/to/adb` if yours lives somewhere else.

macOS and Linux both work, and CI runs the checks on both. The device is reached over TCP, so
Linux needs no udev rules; on macOS, Local Network privacy can keep adb off the network (see
[Troubleshooting](#troubleshooting)).

The profile is picked by matching `ro.product.model` against `devices/*/device.conf`; pass
`--device <profile>` to choose explicitly. Commands that change the TV refuse one whose
`ro.product.device` is not the profile's — another device's package list is how playback breaks —
unless `--force` says you compared the two with `verify` first. A different Android release, or a
firmware update since the TV's first backup, is reported as a warning. (`firetv-stick-hd` was the
first name of the Fire TV profile; it still works and points at `firetv-stick-4k-max-2023`.) With exactly one device attached, or exactly one
advertising Android's wireless debugging over mDNS, it is detected automatically:

```sh
export DEVICE=192.168.1.50:5555        # only if several devices are attached
```

## Usage

```text
./tweak.sh [options] <command> [arguments]

  info                  device summary
  backup                snapshot which packages are already disabled (the first one is kept as the baseline)
  debloat [tiers...]    disable packages (default tiers come from the profile)
  restore [--apps]      undo this tool: its packages, settings and launcher; --apps also its sideloads
  tune                  apply the profile's settings.conf, trim caches
  apps [package...]     sideload the profile's apps.conf (checksum-pinned); optional ones by name
  apps status           each app in apps.conf: the version installed, and its pin
  verify                DRM props, protected packages, drift, the clock, launcher
  status                list currently disabled packages
  launch <package>      start an app with no home-screen icon
  home [package|show]   show or set the launcher
  dns [host|off|auto|show]    Private DNS: a DNS-over-TLS hostname, off, or Android's default
  dns unlock            a TV whose clock went back after losing power, locked out by its Private DNS hostname
  sleep [minutes|never|show]  display-off and device-sleep timers
  adb-off               turn off ADB debugging when you are done

options, anywhere on the line:
  --device <profile>    use devices/<profile> instead of matching the TV's model
  --deep                verify: also launch each installed media app (takes over the TV)
  --new-device          start a separate record for a second TV of the same model
  --force               change a TV that is not the device its profile was built for; dns: set a hostname
                        on a TV that sets its clock over DNS, which can lock it out (see dns unlock)
  --upgrade             apps: install the pins over the versions installed (Play Store apps are left to the store)
  --dry-run             show what a command would change; nothing on the TV or in its state changes
  -h, --help            usage; never touches the TV
  --version             print the version
```

Arguments are checked before anything connects: an unknown tier, a hostname that Private DNS
cannot use (an IP address, a name without a dot), or anything with shell syntax in it is refused
with exit code 2.

First run — `verify` first, so you can tell a regression from a pre-existing fault, and a dry run
to see exactly what will change:

```sh
./tweak.sh verify
./tweak.sh debloat --dry-run && ./tweak.sh tune --dry-run
./tweak.sh backup && ./tweak.sh debloat && ./tweak.sh tune
./tweak.sh verify
```

`debloat` appends everything it disables to `applied.txt` in the TV's state directory (see
[Layout](#layout)), and every setting written goes to `settings.txt` with its original value,
recorded before the write; a disable that got no answer is recorded too, as it may have landed.
`restore` reverses exactly those, so it stays correct after you edit `packages.conf` and
never touches what you had already disabled yourself. Packages and settings are restored
independently; whatever fails stays recorded and `restore` exits 1, so running it again finishes
the job. A package or app that the TV no longer has, removed by hand or by a firmware update, has
nothing left to undo and leaves the record. A TV that stops answering ends the run instead of turning every remaining step into a
failure, and each adb call gives up after `TWEAK_TIMEOUT` seconds (60 by default). A read that
fails is an error, never an empty answer.

State is kept per TV, keyed by its serial number (`ro.serialno`). A TV the profile has not been
used on before is refused, which guards against DHCP handing the IP to another TV; for a second TV
of the same model, add `--new-device` once and it gets its own record.

Run `verify` after reboots and after installing anything: some firmware re-enables packages on
its own, and `verify` reports exactly which ones drifted. `info` shows the firmware's security
patch level, the one reading over ADB of how far behind the system is; whether an update is
waiting, only the TV's own settings screen knows.

## Profiles

```text
devices/<profile>/
  README.md        what was verified, the tiers, and the device's quirks
  device.conf      model, device codename, default tiers, accepted launchers, props to verify
  packages.conf    tiered package list with rationale
  keep.conf        packages that are never disabled, whatever packages.conf says
  apps.conf        sideload targets as <package>|<url>|<sha256>[|optional]; `play` as url opens the store
  settings.conf    <namespace> <key> <value> lines applied by `tune`
```

Adding a device is adding a directory. Start from `pm list packages` on the device, put the
launcher, input stack, DRM services and every streaming app in `keep.conf`, and grow
`packages.conf` from what `dumpsys meminfo` and `dumpsys package` tell you; [CONTRIBUTING.md](CONTRIBUTING.md)
has the steps. `test.sh` checks that every profile parses, names a launcher, has all of its default
tiers, and never lists a kept package; `test-flows.sh` runs every command against a simulated TV.

## Safety

`keep.conf` is enforced independently of `packages.conf`, so editing the package list cannot
break playback. The streaming apps named in `media_apps` are protected the same way. It fails
closed: without a `keep.conf` that lists packages, or with a profile line it cannot read safely (a
package name with shell syntax in it, a plain-http download, a missing checksum), nothing runs.
Every profile file is read the same way, so CRLF endings, stray spaces and `# comments` after an
entry are harmless; `device.conf` is read as data and never executed.

`verify` checks the DRM props named in `device.conf`, that nothing kept is disabled, that disabled
packages stayed disabled, that settings held, that sideloads are present, and that the home screen
resolves to an accepted launcher. `--deep` also launches each installed streaming app; it takes
over the TV. A recorded package or setting that the profile has since dropped is reported, not
failed, when the TV has put it back: nothing would apply it again, and `restore` still clears it.

**Firmware updates stay on by default.** Each profile has an `ota` tier that disables the
updaters it can, and on Fire TV sets `ota_disable_automatic_update`, but it is opt-in
(`debloat ota`): it stops security fixes too, on a device that is always online. Updates can also
add packages or bring back disabled ones, which is why `verify` warns when the firmware build
changed since the TV's first backup. If you block updates, lift the block now and then (`restore`
does), update, and run `debloat` and `verify` again.

**Turn ADB off when you are done.** This tool needs ADB debugging, and ADB over TCP — port 5555
especially, which is unencrypted and advertised over mDNS — lets anything on the network that gets
past the authorisation prompt run commands on the TV. `./tweak.sh adb-off` turns it off (the tool
cannot reach the TV afterwards); turn it back on under Developer options when you next need it.
Do not count on a reboot to close the port: the Sharp's answers again after one.

`verify` shows the DRM flags are advertised, not that a licence was fetched. Playback was confirmed
by hand on each verified device after the full debloat and `tune`.

`apps` downloads over HTTPS only, redirects included, and refuses any APK whose checksum differs
from the pin; each pin in `apps.conf` was checked against the digest its project publishes, on the
date given. An app that is already installed is left alone, whatever its version, and entries
marked `optional` are installed only when named. `apps status` lists each app's installed version
beside its pin, `apps --upgrade` installs the pins over what is there (Android refuses a downgrade,
and a Play Store app is the store's to update), and `check-pins.sh` says when a pin has fallen
behind its project. What `apps` installs is recorded, and
`restore --apps` removes it. Both verified devices are 32-bit (`armeabi-v7a`) and reject
`arm64-v8a`-only builds.

## In a homelab

The TV is one host among others: it needs a fixed address, a router that lets its Private DNS
through, ADB that is off when nothing uses it, the right Home Assistant integration, and a
`verify` that runs without you. [docs/homelab.md](docs/homelab.md) covers each, with the OpenWrt
rule and a systemd timer in `homelab/`.

## Undo and uninstall

To return a TV to how it was and stop using the tool:

1. `./tweak.sh restore --apps` re-enables what the tool disabled, rolls its settings back, puts
   the previous launcher back and uninstalls what `apps` installed. It exits 1 if anything is left;
   fix the cause it prints and run it again until it exits 0. `status` lists what is still
   disabled.
2. `./tweak.sh adb-off`, or turn off ADB and wireless debugging under Developer options.
3. Only then delete the clone and the TV's state directory (see [Layout](#layout)): until `restore`
   has finished, the state directory is the only record of what to undo.

Not undone: caches trimmed by `tune`, apps installed by hand from the Play Store, and filtering
set up on your DNS resolver.

## Troubleshooting

- **"no device" / "several devices found"**: set `DEVICE=<ip>:<port>`; `adb devices` and
  `adb mdns services` show what adb sees.
- **"adb cannot reach … No route to host" on macOS**: macOS's Local Network privacy keeps a
  program off the local network until it is allowed in, and answers with this error instead of a
  prompt. Allow the app you run `tweak.sh` from (iTerm2, VS Code and the like; Terminal needs
  nothing) under System Settings → Privacy & Security → Local Network, then run `adb kill-server`
  and try again: the adb server keeps the permission of whichever app started it, Android Studio
  for one. The same block hides the TV from adb's mDNS discovery, so "no device" can be this too.
- **"… has not authorised this computer"**: the TV does not know this computer's adb key, or has
  forgotten it: Android drops a key that has not connected for seven days. `tweak.sh` waits
  `TWEAK_TIMEOUT` seconds for the prompt on the TV's screen to be accepted; wake the TV, run the
  command again, and accept with *Always allow from this computer* ticked. If no prompt shows,
  pair again with `adb pair`, as for a first connection over wireless debugging.
- **"this TV (serial …) is new to profile …"**: `DEVICE` points at a TV the profile has not
  changed before. Fix `DEVICE`, or add `--new-device` once for a second TV of the same model.
- **"this TV is '…', but profile … was built for '…'"**: the profile is for another device. Compare
  with `./tweak.sh --device <profile> verify` before reaching for `--force`.
- **"No internet" after `dns`**: the resolver was not reachable over DNS-over-TLS (port 853).
  `./tweak.sh dns auto` returns to Android's default; see the device README.
- **"No internet" after the TV lost power, with Private DNS on a hostname**: its clock is back at
  the firmware's build date and the resolver's certificate is newer, so it validates nothing, and a
  TV that sets its clock over DNS cannot fix that by itself. `verify` says so; `./tweak.sh dns
  unlock` gets it out. The Fire TV profile asks for `--force` before setting a hostname for this
  reason, and a stick on a TV's or projector's USB port loses power whenever that goes to standby.
- **`verify` reports drift after a reboot or an update**: re-run the command it names, for example
  `./tweak.sh debloat alexa`.
- **A command stops with "no answer within 60s"**: the TV went to sleep or dropped off the
  network. Wake it and run the command again; what was done so far is recorded.
- **`apps` waits at an install, or stops with "no answer within 900s"**: look at the TV. Android
  may be waiting for you to confirm the install, as Play Protect does for sideloaded apps; answer
  with the remote and run `apps` again, which skips what is already installed.
- **`home` says "Home still goes to …"**: `home` sets a preference, which Android ignores while a
  launcher with a higher HOME priority is enabled, as the stock ones on Fire OS and Google TV are.
  The device README says what takes the Home button over there.

## Layout

```text
tweak.sh         the tool
test.sh          self-test for the parsing logic and every profile; no device required
test-flows.sh    every command end to end against a simulated TV; no device required
check-pins.sh    compares the app pins with what each project publishes (run weekly by CI)
devices/         one directory per device, see Profiles
docs/homelab.md  the network around the TV: Private DNS, ADB, Home Assistant, verify on a timer
homelab/         tv-verify.sh with its systemd units, and the OpenWrt rule
```

The undo record lives outside the clone, one directory per TV, so a re-clone or `git clean -fdx`
cannot take it away: `~/.local/state/tv-tweak/<profile>/<serial>/` (or under `$XDG_STATE_HOME`),
`~/Library/Application Support/tv-tweak/<profile>/<serial>/` on macOS, or `$TWEAK_STATE` if set.
Every command that changes something prints the path.

```text
<profile>/<serial>/
  baseline.txt     what was already disabled before the tool first ran; never rewritten
  snapshot-*.txt   every later `backup`
  applied.txt      what the tool disabled; the exact input to `restore`
  settings.txt     every setting written, as `<namespace> <key> <applied> <original>`
  build.txt        the firmware build at the first backup, or the first run on state older than 0.1.0
  log.txt          one line per run that changed something, in UTC
```

Keep it until you have run `restore`: it is the only record of what to undo. State from earlier
versions, in `backups/<profile>/` inside the clone, moves there the first time its TV is connected.

## Notices

Use at your own risk. The tool changes system settings and disables preinstalled software on a
device you own; it is provided as is, without warranty (see [LICENSE](LICENSE)). Apps installed by
`apps` come from their publishers, under their own licences and terms.

Not affiliated with or endorsed by Amazon, Google, Sharp or the publishers of the listed apps.
Amazon, Fire TV and all related marks are trademarks of Amazon.com, Inc. or its affiliates. Android,
Google TV and YouTube are trademarks of Google LLC. Other names belong to their owners.

## License

MIT — see [LICENSE](LICENSE).
