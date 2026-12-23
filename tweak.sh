#!/bin/sh
# tweak — debloat and tune an Android TV device over ADB. No root required.
# Everything device-specific lives in devices/<profile>/; the README lists the verified devices.
set -eu

VERSION=0.1.0
# Follow links to the script itself, so a symlink in ~/bin still finds devices/.
self=$0
while [ -L "$self" ]; do
    link=$(readlink "$self")
    case $link in /*) self=$link ;; *) self=$(dirname -- "$self")/$link ;; esac
done
HERE=$(CDPATH='' cd -- "$(dirname -- "$self")" && pwd)
DEVICE=${DEVICE:-}
ADB=${ADB:-adb}
# Android Studio installs platform-tools but does not put it on PATH. Only guess when the caller
# did not name one, so an explicit ADB= still fails loudly instead of being silently replaced.
if [ "$ADB" = adb ] && ! command -v adb >/dev/null 2>&1; then
    for c in "$HOME/Library/Android/sdk/platform-tools/adb" \
             "$HOME/Android/Sdk/platform-tools/adb" \
             /usr/local/bin/adb /opt/homebrew/bin/adb; do
        if [ -x "$c" ]; then ADB=$c; break; fi
    done
fi
PROFILE=${TWEAK_PROFILE:-}
CONF=${TWEAK_CONF:-}
MEDIA_APPS=${TWEAK_MEDIA_APPS:-}
# The undo record lives outside the clone, one directory per TV, so a re-clone or `git clean -fdx`
# cannot take it away and two TVs of one model cannot overwrite each other's.
if [ -n "${TWEAK_STATE:-}" ]; then STATE_ROOT=$TWEAK_STATE
elif [ "$(uname -s)" = Darwin ]; then STATE_ROOT="$HOME/Library/Application Support/tv-tweak"
else STATE_ROOT="${XDG_STATE_HOME:-$HOME/.local/state}/tv-tweak"
fi
STATE=; LOGGING=; NEW_DEVICE=; FORCE=; DRY_RUN=; WITH_APPS=; UPGRADE=

die() { echo "error: $*" >&2; if [ -n "$LOGGING" ]; then log "error: $*"; fi; exit 1; }
usage_error() { echo "error: $*" >&2; echo "see: $0 --help" >&2; exit 2; }
profiles() { for d in "$HERE"/devices/*/; do basename "$d"; done | tr '\n' ' '; }

# Everything that ends up on the TV's command line goes through one of these first: `adb shell`
# joins its arguments with spaces and the TV's shell parses the result, so an unchecked value is
# a command.
is_tok() { case $1 in ''|*[!A-Za-z0-9_.:-]*) return 1 ;; esac; }
is_pkg() { case $1 in ''|*[!A-Za-z0-9_.]*|[!A-Za-z]*|*.|*..*|*.[!A-Za-z]*) return 1 ;; esac; }
is_profile() { case $1 in ''|-*|*[!a-z0-9-]*) return 1 ;; esac; }
# Private DNS takes a hostname only: an IP address, like any name that does not resolve, leaves the
# TV with no DNS at all.
is_host() {
    case $1 in ''|-*|.*|*.|*..*|*[!A-Za-z0-9.-]*) return 1 ;; *[!0-9.]*) ;; *) return 1 ;; esac
    case $1 in *.*) return 0 ;; esac
    return 1
}
is_component() { case $1 in */*) is_pkg "${1%%/*}" && case ${1#*/} in ''|*[!A-Za-z0-9_.\$]*) false ;; esac ;; *) false ;; esac; }
valid_minutes() { case $1 in ''|0*|*[!0-9]*|??????*) return 1 ;; esac; [ "$1" -le 35791 ]; }
NL='
'

# Every adb call has a time limit: a TV that stops answering would otherwise hang the run. GNU
# timeout on Linux, gtimeout from Homebrew, otherwise perl's alarm, which macOS ships. --foreground
# keeps Ctrl+C reaching adb.
ADB_TIMEOUT=${TWEAK_TIMEOUT:-60}
case $ADB_TIMEOUT in ''|0*|*[!0-9]*) die "TWEAK_TIMEOUT must be a number of seconds" ;; esac
if timeout --foreground 1 true 2>/dev/null; then TIMER='timeout --foreground'
elif command -v timeout >/dev/null 2>&1; then TIMER='timeout'
elif command -v gtimeout >/dev/null 2>&1; then TIMER='gtimeout --foreground'
elif command -v perl >/dev/null 2>&1; then TIMER=perl
else TIMER=
fi
# shellcheck disable=SC2016,SC2086  # perl code in single quotes; TIMER may carry --foreground
timed() {
    secs=$1; shift
    case $TIMER in
        '') "$@" ;;
        perl) perl -e 'alarm shift @ARGV; exec @ARGV or die "exec: $!\n"' "$secs" "$@" ;;
        *) $TIMER "$secs" "$@" ;;
    esac
}

# stdin is closed: `adb shell` otherwise consumes the caller's stdin, which silently
# swallows the rest of the input in `while read ... done < file` loops.
sh_() { timed "$ADB_TIMEOUT" "$ADB" -s "$DEVICE" shell "$@" </dev/null; }
kept() { printf '%s\n' "$PROTECTED" | grep -qxF -- "$1"; }

# Reads from the TV. A failed read is an error, never an empty answer: an unreadable list of disabled
# packages, as right after a reboot, would make verify print "ok" and backup record nothing.
dev() { _out=$(sh_ "$@") || return 1; printf '%s\n' "$_out" | tr -d '\r'; }
pkg_list() {
    _out=$(dev "pm list packages $1") || die "could not read the package list from $DEVICE (pm list packages $1)"
    printf '%s\n' "$_out" | sed -n 's/^package://p'
}
# After a failure: is the TV still answering? A lost connection stops the run instead of turning
# every remaining step into a FAILED line.
alive() { sh_ true >/dev/null 2>&1; }
# True only when the TV answers that a package is not installed: one removed since, by hand or by a
# firmware update, leaves nothing to undo, while a TV that cannot say keeps the record.
not_on_tv() {
    is_pkg "$1" || return 1
    _l=$(dev "pm list packages $1") || return 1
    ! printf '%s\n' "$_l" | grep -qxF -- "package:$1"
}
# The TV's own reason for a failure, short: $1 is what it printed, $2 the exit status, $3 the time
# limit it ran under. A timed-out call ends in 124 (timeout), 142 (perl's alarm) or, when timeout's
# own signal reaches it first, 143.
reason() {
    case $2 in 124|137|142|143) echo "no answer within ${3:-$ADB_TIMEOUT}s"; return ;; esac
    case $1 in
        *'error: device'*|*'error: closed'*|*'no devices'*|*offline*) echo "lost the connection" ;;
        *SecurityException*|*'protected package'*) echo "protected by the system" ;;
        *'Unknown package'*|*'Unknown component'*|*'not installed'*) echo "not installed" ;;
        '') echo "exit status $2" ;;
        *) printf '%s\n' "$1" | tr -d '\r' | sed '/^[[:space:]]*$/d' | tail -1 ;;
    esac
}
# Quotes a value for the TV's shell, which re-parses everything `adb shell` sends.
q() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# Every profile file goes through this one filter, so CRLF endings, stray spaces and a comment after
# an entry mean the same everywhere: read any other way, "pkg # note" in keep.conf names a different
# package and leaves pkg unprotected. A comment is a # at the start of a line or after whitespace, so
# a URL fragment survives.
conf_lines() {
    tr -d '\r' < "$1" | sed 's/^#.*//; s/[[:space:]]#.*//; s/^[[:space:]]*//; s/[[:space:]]*$//' \
        | grep -v '^$' || true
}

# device.conf is data, not code: only key="value" lines with known keys and plain characters.
read_device_conf() {
    model=; device=; tiers=; launcher=; media_apps=; props=; android=; clock_needs_dns=
    while IFS= read -r line; do
        case $line in
            '') continue ;;
            [a-z]*=\"*\") key=${line%%=*}; val=${line#*=\"}; val=${val%\"} ;;
            *) die "$1: expected key=\"value\", got: $line" ;;
        esac
        case $val in *[!A-Za-z0-9_.=:/,+' '-]*) die "$1: unexpected character in $key" ;; esac
        case $key in
            model) model=$val ;;
            device) device=$val ;;
            tiers) tiers=$val ;;
            launcher) launcher=$val ;;
            media_apps) media_apps=$val ;;
            props) props=$val ;;
            android) android=$val ;;
            clock_needs_dns) clock_needs_dns=$val ;;
            *) die "$1: unknown key '$key'" ;;
        esac
    done <<EOF
$(conf_lines "$1")
EOF
    if [ -z "$model" ] || [ -z "$device" ] || [ -z "$tiers" ] || [ -z "$launcher" ]; then
        die "$1 must set model, device, tiers and launcher"
    fi
    for x in $tiers $android; do is_tok "$x" || die "$1: bad value '$x'"; done
    for x in $launcher $media_apps; do is_pkg "$x" || die "$1: '$x' is not a package name"; done
    for x in $props; do
        if ! is_tok "${x%%=*}" || ! is_tok "${x#*=}"; then die "$1: props wants key=value pairs, got '$x'"; fi
    done
    case $clock_needs_dns in ''|yes|no) ;; *) die "$1: clock_needs_dns is yes or no, not '$clock_needs_dns'" ;; esac
}

# Prints each malformed line of a profile file; a profile with one stops the run.
bad_lines() {
    case $2 in
        packages) conf_lines "$1" | while read -r tier pkg rest; do
                      { is_tok "$tier" && is_pkg "${pkg:-}" && [ -z "${rest:-}" ]; } || echo "  $tier ${pkg:-} ${rest:-}"
                  done ;;
        keep)     conf_lines "$1" | while read -r pkg rest; do
                      { is_pkg "$pkg" && [ -z "${rest:-}" ]; } || echo "  $pkg ${rest:-}"
                  done ;;
        settings) conf_lines "$1" | while read -r ns key value tier rest; do
                      case $ns in global|secure|system) ;; *) echo "  $ns $key"; continue ;; esac
                      { is_tok "${key:-}" && is_tok "${value:-}" && { [ -z "${tier:-}" ] || is_tok "$tier"; } \
                        && [ -z "${rest:-}" ]; } || echo "  $ns ${key:-} ${value:-} ${tier:-} ${rest:-}"
                  done ;;
        apps)     conf_lines "$1" | while IFS='|' read -r pkg url sum flag rest; do
                      if ! is_pkg "$pkg" || [ -n "${rest:-}" ]; then echo "  $pkg"; continue; fi
                      case ${flag:-} in ''|optional) ;; *) echo "  $pkg: the fourth field can only be 'optional'" ;; esac
                      case $url in
                          play) [ -z "$sum" ] || echo "  $pkg: a play entry takes no checksum" ;;
                          https://*) case $sum in *[!0-9a-f]*|'') echo "  $pkg: checksum is not hex" ;; esac
                                     [ ${#sum} -eq 64 ] || echo "  $pkg: checksum is not a sha256" ;;
                          *) echo "  $pkg: url must be https:// or play" ;;
                      esac
                  done ;;
    esac
}
check_file() {
    bad=$(bad_lines "$1" "$2")
    [ -z "$bad" ] || die "$1 has malformed lines:
$bad"
}

# `--device <name>` or PROFILE= picks devices/<name>. Otherwise ro.product.model is matched
# against every device.conf, which needs a connected device first.
load_profile() {
    if [ -z "$PROFILE" ]; then
        m=$(dev getprop ro.product.model) || die "could not read the model from $DEVICE"
        for d in "$HERE"/devices/*/; do
            if [ -f "$d/device.conf" ] && conf_lines "$d/device.conf" | grep -qxF "model=\"$m\""; then
                PROFILE=$(basename "$d"); break
            fi
        done
        [ -n "$PROFILE" ] || die "no profile in devices/ matches model '$m'. Profiles are made per device, and another device's package list can break playback: see 'Adding a device' in the README, or compare one with '$0 --device <profile> verify'"
    fi
    # This profile's first name was that of a different device: Amazon also sells a Fire TV Stick HD.
    if [ "$PROFILE" = firetv-stick-hd ]; then
        echo "note: profile firetv-stick-hd is now firetv-stick-4k-max-2023 (Fire TV Stick 4K Max, 2nd gen)" >&2
        PROFILE=firetv-stick-4k-max-2023
    fi
    is_profile "$PROFILE" || die "invalid profile name '$PROFILE'"
    PROFILE_DIR="$HERE/devices/$PROFILE"
    [ -f "$PROFILE_DIR/device.conf" ] \
        || die "unknown profile '$PROFILE'; available: $(profiles)"
    read_device_conf "$PROFILE_DIR/device.conf"
    CONF=${CONF:-$PROFILE_DIR/packages.conf}
    [ -f "$CONF" ] || die "$CONF is missing"
    check_file "$CONF" packages
    # Protected packages are enforced independently of packages.conf so a bad edit cannot brick
    # playback — which only holds if keep.conf fails closed.
    [ -s "$PROFILE_DIR/keep.conf" ] \
        || die "$PROFILE_DIR/keep.conf is missing or empty; it keeps playback working, so nothing runs without it"
    check_file "$PROFILE_DIR/keep.conf" keep
    KEEP=$(conf_lines "$PROFILE_DIR/keep.conf")
    [ -n "$KEEP" ] || die "$PROFILE_DIR/keep.conf lists no packages"
    APPS=; SETTINGS=
    if [ -f "$PROFILE_DIR/apps.conf" ]; then
        check_file "$PROFILE_DIR/apps.conf" apps; APPS=$(conf_lines "$PROFILE_DIR/apps.conf")
    fi
    if [ -f "$PROFILE_DIR/settings.conf" ]; then
        check_file "$PROFILE_DIR/settings.conf" settings; SETTINGS=$(conf_lines "$PROFILE_DIR/settings.conf")
    fi
    MEDIA_APPS=${MEDIA_APPS:-$media_apps}
    for x in $MEDIA_APPS; do is_pkg "$x" || die "MEDIA_APPS: '$x' is not a package name"; done
    # Streaming apps are protected too, whether or not keep.conf repeats them.
    # shellcheck disable=SC2086  # media_apps is a space-separated list of package names
    PROTECTED=$({ printf '%s\n' "$KEEP"; printf '%s\n' $MEDIA_APPS; } | sort -u)
}

# Every setting this tool writes is recorded first, with the value it replaces, so `verify` can prove
# it survived a reboot and `restore` can put the original back. Recording before writing means a
# write that lands just as the connection drops cannot leave the tuned value to be taken for the
# original next time.
put_setting() {
    if ! old=$(dev settings get "$1" "$2"); then
        echo "  FAILED   $2: could not read its current value" >&2; return 1
    fi
    case $old in *"$NL"*) echo "  FAILED   $2: its current value spans lines; left alone" >&2; return 1 ;; esac
    if [ -n "$DRY_RUN" ]; then
        if [ "$old" = "$3" ]; then echo "  $2 is already $3"; else echo "  would set $2: $old -> $3"; fi
        return 0
    fi
    # "null" is how `settings get` says unset; any other value is kept shell-quoted, spaces and all.
    [ "$old" = null ] || old=$(q "$old")
    # Keep the first original ever seen: re-running tune must not record our own value as the
    # thing to roll back to.
    if prev=$(awk -v n="$1" -v k="$2" '$1 == n && $2 == k {sub(/^[^ ]+ [^ ]+ [^ ]+ ?/, ""); print; f = 1; exit}
                                      END {exit !f}' "$SETTINGS_FILE" 2>/dev/null); then
        old=$prev
    fi
    mkdir -p "$STATE"
    { awk -v n="$1" -v k="$2" '!($1 == n && $2 == k)' "$SETTINGS_FILE" 2>/dev/null || true
      printf '%s\n' "$1 $2 $3 $old"; } > "$SETTINGS_FILE.tmp"
    mv "$SETTINGS_FILE.tmp" "$SETTINGS_FILE"
    if out=$(sh_ settings put "$1" "$2" "$3" 2>&1); then
        echo "  $2 = $3"
    else
        rc=$?; echo "  FAILED   $2: $(reason "$out" "$rc")" >&2; return 1
    fi
}

# Older macOS releases ship shasum but not sha256sum; most Linux distributions ship the reverse.
sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

# TV-only apps declare LEANBACK_LAUNCHER only; sideloaded phone apps declare LAUNCHER only.
# Trying just one silently fails to start half of them.
start_pkg() {
    for cat in android.intent.category.LEANBACK_LAUNCHER android.intent.category.LAUNCHER; do
        if sh_ monkey -p "$1" -c "$cat" 1 2>/dev/null | grep -q 'Events injected'; then
            return 0
        fi
    done
    return 1
}

# Emits packages for the given tiers, minus anything on KEEP.
tier_pkgs() {
    for t in "$@"; do
        conf_lines "$CONF" | awk -v t="$t" '$1 == t {print $2}'
    done | sort -u | while read -r p; do
        if kept "$p"; then
            echo "skip (protected): $p" >&2
        else
            echo "$p"
        fi
    done
}

# A launcher set with `home` is only a preferred activity. Android consults it among launchers of
# equal HOME priority, so where the stock launcher declares a higher one, as on Google TV and Fire
# OS, Home keeps going there although set-home-activity printed Success. home_pref is what was set,
# home_resolved is where Home goes, and home_activity is the setting to record and put back.
home_pref() {
    xml=$(dev dumpsys package preferred-xml) || return 1
    printf '%s\n' "$xml" | awk '
        /<item name="/ { sub(/.*<item name="/, ""); sub(/".*/, ""); item = $0 }
        /android\.intent\.category\.HOME/ && item != "" { print item; exit }'
}
# Whether a package has an accessibility service enabled: that is how a launcher takes the Home button
# over on Fire OS and Google TV while Android still resolves Home to the stock one.
takes_home() { dev 'settings get secure enabled_accessibility_services' 2>/dev/null | grep -qF -- "$1/"; }

home_resolved() {
    res=$(dev 'cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME --user 0') \
        || return 1
    printf '%s\n' "$res" | tail -1
}
home_activity() {
    pref=$(home_pref) || return 1
    if [ -n "$pref" ]; then echo "$pref"; return 0; fi
    home_resolved
}

# A TV that does not trust this computer's key puts a prompt on its screen and holds the connection
# until somebody answers. That is not only a first connection: Android forgets a key that has not
# connected for a week, so a TV that needed no prompt last month asks again. The connection is the
# one the answer belongs to, so it is waited on, for as long as any adb call gets.
await_auth() {
    echo "$DEVICE has not authorised this computer: accept the debugging prompt on its screen with the remote, 'Always allow' ticked (waiting up to ${ADB_TIMEOUT}s)" >&2
    n=0
    while [ "$n" -lt "$ADB_TIMEOUT" ]; do
        sleep 1; n=$((n + 1))
        if sh_ true >/dev/null 2>&1; then return 0; fi
    done
    return 1
}

connect() {
    command -v "$ADB" >/dev/null 2>&1 \
        || die "adb not found. Install Android platform-tools and put it on PATH, or set ADB=/path/to/adb"
    if [ -z "$DEVICE" ]; then
        DEVICE=$("$ADB" devices | awk '$2=="device" {print $1}' | head -2 | tr '\n' ' ')
        how="the only device adb lists"
        # Both classic TCP adb and Android 11+ wireless debugging (which moves to a new port on
        # every boot) advertise themselves over mDNS, so look there before giving up.
        if [ -z "$DEVICE" ]; then
            DEVICE=$("$ADB" mdns services 2>/dev/null | awk '$2=="_adb._tcp" || $2=="_adb-tls-connect._tcp" {print $3}' | sort -u | head -2 | tr '\n' ' ')
            how="found over mDNS"
        fi
        # Last, a TV adb lists as unauthorised: it is there, and the wait below is what gets it
        # authorised. After the others, so a phone on USB that never trusted this computer does not
        # stand in for a TV that mDNS finds.
        if [ -z "$DEVICE" ]; then
            DEVICE=$("$ADB" devices | awk '$2=="unauthorized" {print $1}' | head -2 | tr '\n' ' ')
            how="listed by adb, not authorised yet"
        fi
        case "$DEVICE" in
            '')       die "no device. Set DEVICE=<ip>:<port> or connect one first" ;;
            *' '*' ') die "several devices found — set DEVICE to one of: $DEVICE" ;;
            # Say which TV was picked: anything on the network can advertise itself.
            *)        DEVICE=${DEVICE% }; echo "using $DEVICE ($how)" >&2 ;;
        esac
    fi
    # A dropped device leaves a stale offline transport that `adb connect` reports as
    # already-connected, so the next `adb shell` fails. Tear it down and retry.
    i=0
    while :; do
        said=$("$ADB" connect "$DEVICE" 2>&1) || true
        if why=$(sh_ true 2>&1); then break; fi
        case $said$why in
            *'failed to authenticate'*|*unauthorized*)
                if await_auth; then break; fi
                # Dropped, so the next run asks on a fresh connection instead of waiting on a prompt
                # that may no longer be on the screen.
                "$ADB" disconnect "$DEVICE" >/dev/null 2>&1 || true
                die "$DEVICE has not authorised this computer: nobody accepted the debugging prompt on its screen within ${ADB_TIMEOUT}s. Wake the TV, run this again and accept it with 'Always allow' ticked; if no prompt shows, pair again with 'adb pair'. Android forgets a computer that has not connected for a week" ;;
        esac
        i=$((i + 1))
        if [ "$i" -ge 3 ]; then
            # macOS's Local Network privacy turns a program it has not allowed away with this same
            # error, port open or not, and the adb server keeps the permission of the app that started it.
            case $(uname -s):$said in
                Darwin:*'No route to host'*)
                    die "adb cannot reach $DEVICE: No route to host. If the TV is on, macOS's Local Network privacy is probably blocking adb: allow the app you run this from under System Settings > Privacy & Security > Local Network (Terminal needs nothing), then run '$ADB kill-server' and try again; the adb server keeps the permission of the app that started it, Android Studio for one" ;;
            esac
            die "no shell on $DEVICE after $i attempts — check ADB debugging, authorisation, and that the device is awake"
        fi
        "$ADB" disconnect "$DEVICE" >/dev/null 2>&1 || true
        sleep 2
    done
}

# The TV's state directory is keyed by its serial number, so each TV keeps its own record.
load_state() {
    SERIAL=$(dev getprop ro.serialno) || die "could not read the serial number from $DEVICE"
    case $SERIAL in
        ''|*[!A-Za-z0-9_.-]*) die "$DEVICE reports a serial number this tool cannot use as a name: '$SERIAL'" ;;
    esac
    BUILD=$(dev getprop ro.build.fingerprint) || die "could not read the firmware build from $DEVICE"
    STATE="$STATE_ROOT/$PROFILE/$SERIAL"
    BASELINE="$STATE/baseline.txt"; APPLIED="$STATE/applied.txt"; SETTINGS_FILE="$STATE/settings.txt"
    migrate_legacy
    # A baseline without a build is state that came from backups/, which never recorded one, and
    # firmware_warnings had nothing to compare for that TV. The build it had then is not known, so
    # note the one it has now: the next change is reported. Where the directory cannot be written,
    # the run goes on without the warning.
    if [ -z "$DRY_RUN" ] && [ -f "$BASELINE" ] && [ ! -f "$STATE/build.txt" ]; then
        { echo "$BUILD" > "$STATE/build.txt"; } 2>/dev/null || true
    fi
}

# Before 0.1.0 the state lived in backups/<profile>/ inside the clone, with the serial in serial.txt.
# Move it the first time its TV is seen, so nothing recorded is lost; the oldest snapshot becomes
# the baseline.
migrate_legacy() {
    names=$PROFILE
    if [ "$PROFILE" = firetv-stick-4k-max-2023 ]; then names="firetv-stick-hd $PROFILE"; fi
    for name in $names; do
        old="$HERE/backups/$name"
        [ -d "$old" ] || continue
        case $(cat "$old/serial.txt" 2>/dev/null || true) in
            "$SERIAL") ;;
            '') echo "note: $old has no serial.txt; if it belongs to this TV, move its files to $STATE" >&2; continue ;;
            *) continue ;;
        esac
        if [ -e "$STATE" ]; then echo "note: left $old alone: $STATE already exists" >&2; continue; fi
        if [ -n "$DRY_RUN" ]; then
            echo "note: a real run moves this TV's state from $old to $STATE; reading it there for now" >&2
            STATE=$old; BASELINE="$old/latest.txt"; APPLIED="$old/applied.txt"; SETTINGS_FILE="$old/settings.txt"
            return 0
        fi
        mkdir -p "$STATE"
        for f in "$old"/* "$old"/.[!.]*; do
            if [ ! -e "$f" ] && [ ! -L "$f" ]; then continue; fi
            case ${f##*/} in
                latest.txt|serial.txt) rm -f "$f" ;;
                state-*) mv "$f" "$STATE/snapshot-${f##*/state-}" ;;
                *) mv "$f" "$STATE/" ;;
            esac
        done
        for f in "$STATE"/snapshot-*; do
            if [ -e "$f" ]; then cp "$f" "$BASELINE"; fi
            break
        done
        rmdir "$old" "$HERE/backups" 2>/dev/null || true
        echo "moved this TV's state from $old to $STATE" >&2
    done
}

# DEVICE is an IP, which DHCP can reassign. A TV this profile has not been used on is refused unless
# --new-device says it is meant, so the next TV to get that address is not changed by mistake.
check_known() {
    if [ -d "$STATE" ] || [ -n "$NEW_DEVICE" ]; then return 0; fi
    known=
    for d in "$STATE_ROOT/$PROFILE"/*/; do
        if [ -d "$d" ]; then known="$known $(basename "$d")"; fi
    done
    [ -z "$known" ] || die "this TV (serial $SERIAL) is new to profile $PROFILE, which has been used on:$known. If DEVICE points at the wrong TV, fix that; for a second TV of this model, add --new-device"
}

# Package lists made on another device are how playback gets broken, so changes need the device the
# profile was built for; --force is for someone who has compared the profile with this TV.
check_model() {
    got=$(dev getprop ro.product.device) || die "could not read ro.product.device from $DEVICE"
    if [ "$got" != "$device" ]; then
        [ -n "$FORCE" ] || die "this TV is '$got', but profile $PROFILE was built for '$device'. Another device's package list can break playback: compare first with '$0 --device $PROFILE verify', and add --force only if the profile fits this TV"
        echo "WARN this TV is '$got', profile $PROFILE was built for '$device' (--force)" >&2
    fi
    firmware_warnings >&2
}

# A profile was checked on one firmware. Another Android release, or a build that changed since the
# first backup, can rename packages or bring them back.
firmware_warnings() {
    if [ -n "$android" ]; then
        rel=$(dev getprop ro.build.version.release) || die "could not read the Android release from $DEVICE"
        if [ "$rel" != "$android" ]; then
            echo "WARN this TV runs Android $rel; profile $PROFILE was verified on Android $android — check its lists with verify"
        fi
    fi
    if [ -s "$STATE/build.txt" ] && [ "$(cat "$STATE/build.txt")" != "$BUILD" ]; then
        echo "WARN the firmware changed since this TV's first backup ($(cat "$STATE/build.txt") -> $BUILD): packages may have come back or been renamed"
    fi
}

# One line per run that changes something, in the TV's state directory.
log() { if [ -d "$STATE" ]; then printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$STATE/log.txt"; fi; }
on_exit() {
    rc=$?
    if [ -n "${tmp:-}" ]; then rm -rf "$tmp"; fi
    if [ -n "$LOGGING" ]; then log "$cmd: exit $rc"; fi
}

cmd_info() {
    echo "profile: $PROFILE ($model)"
    # The security patch level is the one reading of how far behind the firmware is that ADB gives; whether an
    # update is waiting only the TV's own settings screen knows.
    for k in ro.product.model ro.product.device ro.build.version.release ro.build.version.security_patch ro.product.cpu.abilist ro.build.fingerprint; do
        v=$(dev getprop "$k") || die "could not read $k from $DEVICE"
        printf '  %-26s %s\n' "$k" "$v"
    done
    v=$(dev 'nproc; grep -E "MemTotal|MemAvailable" /proc/meminfo') || die "could not read cpu and memory from $DEVICE"
    printf '  %-26s %s\n' cpus "$(printf '%s\n' "$v" | head -1)"
    printf '%s\n' "$v" | sed -n 's/^\(Mem[A-Za-z]*\): *\(.*\)/  \1                   \2/p'
    list=$(pkg_list -d) || exit 1
    printf '  %-26s %s\n' "disabled packages" "$(printf '%s\n' "$list" | sed '/^$/d' | wc -l | tr -d ' ')"
}

cmd_backup() {
    list=$(pkg_list -d) || exit 1
    if [ -n "$DRY_RUN" ]; then
        echo "  would record $(printf '%s\n' "$list" | grep -c .) already-disabled packages in $STATE"
        return 0
    fi
    mkdir -p "$STATE"
    # The host's clock in UTC: the TV's may be wrong until it syncs, and its output is not trusted
    # for file names.
    f="$STATE/snapshot-$(date -u +%Y%m%d-%H%M%S).txt"
    { echo "# disabled on $BUILD"; printf '%s\n' "$list" | sed '/^$/d' | sort; } > "$f"
    # The first snapshot is the baseline and stays: one taken after debloat would list this tool's
    # own changes as the owner's, and restore would then leave them alone.
    if [ ! -f "$BASELINE" ]; then cp "$f" "$BASELINE"; echo "baseline: $BASELINE"; fi
    if [ ! -f "$STATE/build.txt" ]; then echo "$BUILD" > "$STATE/build.txt"; fi
    echo "backup: $f ($(grep -vc '^#' "$f") already-disabled packages)"
}

# A tier name that matches nothing would otherwise "disable 0, fail 0" and look like success.
check_tiers() {
    for t in "$@"; do
        conf_lines "$CONF" | awk -v t="$t" '$1 == t {found = 1} END {exit !found}' || {
            # awk, not a case inside $( ): macOS's /bin/sh, bash 3.2, cannot parse that.
            others=$(conf_lines "$CONF" | awk -v d=" $tiers " '!seen[$1]++ && !index(d, " " $1 " ") {printf "%s ", $1}')
            die "unknown tier '$t'. $PROFILE tiers: $tiers (default); ${others% } (opt-in)"
        }
    done
}

# Record what this tool turned off. Restoring from this list rather than from packages.conf keeps
# working after the config is edited, and never re-enables something the user had already disabled
# themselves.
record_applied() {
    if ! grep -qxF -- "$1" "$BASELINE" && ! grep -qxF -- "$1" "$APPLIED"; then
        echo "$1" >> "$APPLIED"
    fi
}

cmd_debloat() {
    # shellcheck disable=SC2086  # deliberate word splitting into separate tier arguments
    if [ $# -eq 0 ]; then set -- $tiers; fi
    check_tiers "$@"
    if [ -z "$DRY_RUN" ]; then
        [ -f "$BASELINE" ] || cmd_backup
        touch "$APPLIED"
    fi
    off=$(pkg_list -d) || exit 1
    echo "tiers: $*"
    ok=0; already=0; fail=0
    for p in $(tier_pkgs "$@"); do
        # Already off, by this tool earlier or by the owner: nothing to do, and nothing to record.
        if printf '%s\n' "$off" | grep -qxF -- "$p"; then
            already=$((already + 1)); continue
        fi
        if [ -n "$DRY_RUN" ]; then echo "  would disable $p"; ok=$((ok + 1)); continue; fi
        if out=$(sh_ pm disable-user --user 0 "$p" 2>&1); then
            ok=$((ok + 1)); echo "  disabled $p"; record_applied "$p"
        else
            rc=$?; fail=$((fail + 1)); echo "  FAILED   $p: $(reason "$out" "$rc")" >&2
            # No answer is not a refusal: a disable that landed anyway would pass for the owner's on the
            # next run, so it is recorded, and restore re-enabling one that stayed on does no harm.
            if ! alive; then
                record_applied "$p"
                die "lost the connection to $DEVICE; the $ok disabled so far are recorded — run debloat again when the TV is back"
            fi
            case $rc in 124|137|142|143) record_applied "$p" ;; esac
        fi
    done
    if [ -n "$DRY_RUN" ]; then echo "would disable $ok, already off $already"
    else echo "disabled $ok, already off $already, failed $fail (restore list: $APPLIED)"
    fi
    if printf '%s\n' "$SETTINGS" | awk -v t=" $* " 'NF == 4 && index(t, " " $4 " ") {f = 1} END {exit !f}'; then
        echo "settings for these tiers:"
        apply_settings "$@" || fail=$((fail + 1))
    fi
    [ "$fail" -eq 0 ]
}

# The original as recorded: shell-quoted since put_setting quotes it, a bare token in records
# written before that, or null/empty for "was unset".
restore_cmd() {
    case $3 in
        null|'') echo "settings delete $1 $2" ;;
        \'*\') inner=${3#\'}; inner=${inner%\'}
               case $(printf '%s' "$inner" | sed "s/'\\\\''//g") in *\'*) return 1 ;; esac
               printf '%s\n' "settings put $1 $2 $3" ;;
        *) is_tok "$3" || return 1; echo "settings put $1 $2 $(q "$3")" ;;
    esac
}

cmd_restore() {
    applied=$APPLIED
    if [ ! -s "$applied" ] && [ ! -s "$SETTINGS_FILE" ] && [ ! -s "$STATE/home.txt" ] \
        && { [ -z "$WITH_APPS" ] || [ ! -s "$STATE/apps.txt" ]; }; then
        die "nothing to restore: no packages, settings or launcher recorded in $STATE"
    fi
    if [ -n "$DRY_RUN" ]; then
        if [ -s "$applied" ]; then
            while read -r p; do [ -z "$p" ] || echo "  would re-enable $p"; done < "$applied"
        fi
        if [ -s "$SETTINGS_FILE" ]; then
            while read -r ns key val old; do
                case $old in null|'') echo "  would unset $key" ;; *) echo "  would restore $key = $old" ;; esac
            done < "$SETTINGS_FILE"
        fi
        if [ -s "$STATE/home.txt" ]; then echo "  would set home back to $(cat "$STATE/home.txt")"; fi
        if [ -n "$WITH_APPS" ] && [ -s "$STATE/apps.txt" ]; then
            while read -r p; do [ -z "$p" ] || echo "  would uninstall $p"; done < "$STATE/apps.txt"
        fi
        return 0
    fi
    gone=; left=0
    # Each list is rewritten with only what could not be undone, so a re-run picks up where this one
    # stopped and verify can still see it; a list goes only once it is empty.
    if [ -s "$applied" ]; then
        n=0; : > "$applied.left"
        while read -r p; do
            [ -n "$p" ] || continue
            if [ -z "$gone" ]; then
                if out=$(sh_ pm enable --user 0 "$p" 2>&1); then
                    echo "  enabled $p"; n=$((n + 1)); continue
                else
                    rc=$?
                    if ! alive; then gone=1
                    elif not_on_tv "$p"; then echo "  gone    $p: no longer on the TV, nothing to re-enable"; continue
                    else echo "  FAILED  $p: $(reason "$out" "$rc")" >&2
                    fi
                fi
            fi
            echo "$p" >> "$applied.left"
        done < "$applied"
        k=$(grep -c . "$applied.left" || true)
        echo "re-enabled $n of $((n + k))"
        if [ "$k" -gt 0 ]; then mv "$applied.left" "$applied"; left=$((left + k)); else rm -f "$applied" "$applied.left"; fi
    fi
    if [ -s "$SETTINGS_FILE" ]; then
        echo "restoring settings:"
        : > "$SETTINGS_FILE.left"
        while read -r ns key val old; do
            [ -n "$key" ] || continue
            if [ -z "$gone" ]; then
                if ! c=$(restore_cmd "$ns" "$key" "$old"); then
                    echo "  FAILED   $key: the recorded original is not a value it can send back: $old" >&2
                elif out=$(sh_ "$c" 2>&1); then
                    case $old in null|'') echo "  unset    $key" ;; *) echo "  restored $key = $old" ;; esac
                    continue
                else
                    rc=$?
                    if alive; then echo "  FAILED   $key: $(reason "$out" "$rc")" >&2; else gone=1; fi
                fi
            fi
            printf '%s\n' "$ns $key $val $old" >> "$SETTINGS_FILE.left"
        done < "$SETTINGS_FILE"
        k=$(grep -c . "$SETTINGS_FILE.left" || true)
        if [ "$k" -gt 0 ]; then mv "$SETTINGS_FILE.left" "$SETTINGS_FILE"; left=$((left + k)); else rm -f "$SETTINGS_FILE" "$SETTINGS_FILE.left"; fi
    fi
    if [ -z "$gone" ] && [ -s "$STATE/home.txt" ]; then
        was=$(cat "$STATE/home.txt")
        if is_component "$was" && sh_ cmd package set-home-activity "$(q "$was")" --user 0 >/dev/null 2>&1; then
            echo "  home is $was again"; rm -f "$STATE/home.txt"
        else
            echo "  FAILED   could not set home back to $was" >&2; left=$((left + 1))
        fi
    fi
    if [ -z "$gone" ] && [ -s "$STATE/apps.txt" ]; then
        if [ -z "$WITH_APPS" ]; then
            echo "left installed (added by apps; restore --apps removes them): $(tr '\n' ' ' < "$STATE/apps.txt")"
        else
            : > "$STATE/apps.txt.left"
            while read -r p; do
                [ -n "$p" ] || continue
                if out=$(timed 120 "$ADB" -s "$DEVICE" uninstall "$p" 2>&1 </dev/null); then
                    echo "  uninstalled $p"
                else
                    rc=$?
                    if not_on_tv "$p"; then
                        echo "  gone     $p: no longer on the TV, nothing to remove"
                    else
                        echo "  FAILED   $p: $(reason "$out" "$rc" 120)" >&2; echo "$p" >> "$STATE/apps.txt.left"; left=$((left + 1))
                    fi
                fi
            done < "$STATE/apps.txt"
            if [ -s "$STATE/apps.txt.left" ]; then mv "$STATE/apps.txt.left" "$STATE/apps.txt"; else rm -f "$STATE/apps.txt" "$STATE/apps.txt.left"; fi
        fi
    fi
    [ -z "$gone" ] || die "lost the connection to $DEVICE; $left entries are still recorded — run restore again when the TV is back"
    if [ "$left" -gt 0 ]; then
        echo "error: $left entries could not be restored and are still recorded; fix the cause above and run restore again" >&2
        return 1
    fi
}

# Settings that name a tier belong to it and are applied by `debloat <tier>`, so an opt-in tier such as
# ota stays opt-in; tune applies the rest.
apply_settings() {
    fail=0
    # Fed by redirect, not a pipe, so the failure count survives the loop.
    while read -r ns key value tier; do
        [ -n "$key" ] || continue
        case " $* " in *" ${tier:--} "*) ;; *) continue ;; esac
        if ! put_setting "$ns" "$key" "$value"; then
            fail=$((fail + 1))
            alive || die "lost the connection to $DEVICE; the settings written so far are recorded"
        fi
    done <<EOF
$SETTINGS
EOF
    [ "$fail" -eq 0 ]
}

cmd_tune() {
    fail=0
    apply_settings - || fail=1
    if [ -n "$DRY_RUN" ]; then echo "  would trim caches"
    elif sh_ pm trim-caches 4G >/dev/null 2>&1; then echo "  caches trimmed"
    else echo "  trim-caches unavailable"
    fi
    [ "$fail" -eq 0 ]
}
cmd_perf() { cmd_tune "$@"; }

# Installs what apps.conf lists, or only the packages named; entries marked optional only when named.
# An app that is already there, at any version, is left alone: reinstalling kills it (a running VPN
# drops), and one that updated itself would fail as a downgrade.
cmd_apps() {
    for p in "$@"; do
        printf '%s\n' "$APPS" | awk -F'|' -v p="$p" '$1 == p {f = 1} END {exit !f}' \
            || die "$p is not in $PROFILE's apps.conf"
    done
    command -v curl >/dev/null 2>&1 || [ -n "$DRY_RUN" ] || die "apps needs curl to download; install it first"
    all=$(pkg_list '') || exit 1
    sel=$*
    # Removed by on_exit; an interrupt ends the run through the same path, so a download goes too.
    tmp=$(mktemp -d)
    fail=0
    while IFS='|' read -r name url want flag; do
        [ -n "$name" ] || continue
        if [ -n "$sel" ]; then
            case " $sel " in *" $name "*) ;; *) continue ;; esac
        elif [ "${flag:-}" = optional ]; then
            continue
        fi
        replace=
        if printf '%s\n' "$all" | grep -qxF -- "$name"; then
            if [ -z "$UPGRADE" ]; then echo "  ok   $name is already installed"; continue; fi
            # --upgrade: the pin goes in over what is there. Android refuses a downgrade by itself, and a
            # Play Store app is the store's to update.
            if [ "$url" = play ]; then echo "  --   $name updates through the Play Store"; continue; fi
            replace=1
        fi
        if [ -n "$DRY_RUN" ]; then echo "  would install $name from $url${replace:+ over the installed version}"; continue; fi
        if [ "$url" = play ]; then
            if sh_ am start -a android.intent.action.VIEW -d "$(q "market://details?id=$name")" >/dev/null 2>&1; then
                echo "  $name: Play Store listing opened on the TV — press Install with the remote"
            else
                echo "  FAILED   $name: could not open the Play Store" >&2; fail=$((fail + 1))
            fi
            continue
        fi
        echo "  fetching $name"
        if ! fetch "$url" "$tmp/$name.apk"; then
            echo "  FAILED   $name: download failed" >&2; fail=$((fail + 1)); continue
        fi
        if [ "$(sha256 "$tmp/$name.apk")" != "$want" ]; then
            echo "  FAILED   $name: checksum mismatch — not installed" >&2; fail=$((fail + 1)); continue
        fi
        if [ -n "$replace" ]; then set -- install -r "$tmp/$name.apk"; else set -- install "$tmp/$name.apk"; fi
        if out=$(timed 900 "$ADB" -s "$DEVICE" "$@" 2>&1 </dev/null); then
            echo "  installed $name${replace:+ (replaced)}"
            grep -qxF -- "$name" "$STATE/apps.txt" 2>/dev/null || echo "$name" >> "$STATE/apps.txt"
        else
            rc=$?; echo "  FAILED   $name: $(reason "$out" "$rc" 900)" >&2; fail=$((fail + 1))
        fi
        rm -f "$tmp/$name.apk"
    done <<EOF
$APPS
EOF
    [ "$fail" -eq 0 ]
}

# Each app in apps.conf: the version installed, or not installed, and the pin it would get from `apps`
# (the release path, or the Play Store). check-pins.sh is what compares the pins with upstream.
cmd_apps_status() {
    all=$(pkg_list '') || exit 1
    printf '%s\n' "$APPS" | while IFS='|' read -r name url want flag; do
        [ -n "$name" ] || continue
        if printf '%s\n' "$all" | grep -qxF -- "$name"; then
            v=$(dev "dumpsys package $name" 2>/dev/null | sed -n 's/^ *versionName=//p' | head -1)
            have="installed ${v:-?}"
        else
            have="not installed"
        fi
        case $url in
            play) pin="Play Store" ;;
            *) pin=${url#*/releases/download/}; [ "$pin" != "$url" ] || pin=${url##*/} ;;
        esac
        printf '  %-28s %-22s pin %s%s\n' "$name" "$have" "$pin" "${flag:+ ($flag)}"
    done
    echo "apps installs what is missing; apps --upgrade puts the pins over what is there; check-pins.sh compares the pins with upstream"
}

# HTTPS only, redirects included, with limits. F-Droid moves a version from repo/ to archive/ once
# newer ones replace it, under the same name and checksum.
fetch() {
    if curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 20 --max-time 1800 --retry 2 \
            -o "$2" "$1"; then
        return 0
    fi
    case $1 in
        https://f-droid.org/repo/*)
            curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 20 --max-time 1800 --retry 2 \
                -o "$2" "https://f-droid.org/archive/${1#https://f-droid.org/repo/}" ;;
        *) return 1 ;;
    esac
}

cmd_verify() {
    rc=0
    echo "--- device props ---"
    for kv in $props; do
        k=${kv%%=*}; want=${kv#*=}
        v=$(dev getprop "$k") || die "could not read $k from $DEVICE"
        if [ "$v" = "$want" ]; then echo "  ok   $k=$v"; else echo "  FAIL $k is '$v', expected '$want'"; rc=1; fi
    done

    echo "--- protected packages enabled ---"
    disabled=$(pkg_list -d) || exit 1
    bad=0
    for p in $PROTECTED; do
        if printf '%s\n' "$disabled" | grep -qxF -- "$p"; then
            echo "  FAIL $p is disabled"; bad=$((bad + 1)); rc=1
        fi
    done
    got=$(dev getprop ro.product.device) || die "could not read ro.product.device from $DEVICE"
    if [ "$got" != "$device" ]; then
        echo "  WARN device is '$got', profile $PROFILE was built for '$device' — review it first"
    fi
    firmware_warnings | sed 's/^/  /'
    if [ "$bad" -eq 0 ]; then echo "  ok   none disabled"; fi

    # Drift check: some firmware re-enables packages on boot, so "nothing is broken" is not
    # the same question as "everything we turned off is still off".
    echo "--- packages this tool disabled are still disabled ---"
    applied=$APPLIED
    if [ -s "$applied" ]; then
        back=; dropped=0
        while read -r p; do
            [ -n "$p" ] || continue
            if ! printf '%s\n' "$disabled" | grep -qxF -- "$p"; then
                # Back on and gone from packages.conf: the profile gave it up, as the Sharp's did with
                # the manual its firmware re-enables at every boot. No tier would turn it off again, so
                # it is not drift; the record stays, and restore clears it.
                if conf_lines "$CONF" | awk -v p="$p" '$2 == p {f = 1} END {exit !f}'; then
                    echo "  FAIL $p was re-enabled"; back="$back $p"; rc=1
                else
                    echo "  --   $p is enabled again, and the profile no longer lists it"; dropped=$((dropped + 1))
                fi
            fi
        done < "$applied"
        if [ -n "$back" ]; then
            # Name the tiers: vizzini, say, sits in the opt-in alexa tier, which plain `debloat` skips.
            again=$(for p in $back; do conf_lines "$CONF" | awk -v p="$p" '$2 == p {print $1; exit}'; done | sort -u | tr '\n' ' ')
            echo "  re-run: $0 debloat ${again% }"
        elif [ "$dropped" -eq 0 ]; then
            echo "  ok   all $(grep -c . "$applied") still disabled"
        else
            echo "  ok   the other $(($(grep -c . "$applied") - dropped)) still disabled"
        fi
    else
        echo "  --   nothing recorded: debloat has not run on this TV, or restore cleared it"
    fi

    echo "--- settings still applied ---"
    if [ -s "$SETTINGS_FILE" ]; then
        drift=0; dropped=0
        while read -r ns key want _; do
            [ -n "$key" ] || continue
            got=$(dev settings get "$ns" "$key") || die "could not read $ns $key from $DEVICE"
            if [ "$got" != "$want" ]; then
                tier=$(printf '%s\n' "$SETTINGS" | awk -v k="$key" '$2 == k && NF == 4 {print $4; exit}')
                case $key in
                    private_dns_*) again="$0 dns" ;;
                    screen_off_timeout|sleep_timeout) again="$0 sleep" ;;
                    # Neither dns nor sleep wrote it, and settings.conf no longer has it: the profile
                    # gave it up, so nothing would set it again and it is not drift.
                    *) if ! printf '%s\n' "$SETTINGS" | awk -v n="$ns" -v k="$key" '$1 == n && $2 == k {f = 1} END {exit !f}'; then
                           echo "  --   $key is '$got', and the profile no longer sets it"; dropped=$((dropped + 1)); continue
                       fi
                       if [ -n "$tier" ]; then again="$0 debloat $tier"; else again="$0 tune"; fi ;;
                esac
                echo "  FAIL $key is '$got', expected '$want' — re-run: $again"; drift=$((drift + 1)); rc=1
            fi
        done < "$SETTINGS_FILE"
        if [ "$drift" -eq 0 ]; then
            if [ "$dropped" -eq 0 ]; then echo "  ok   all $(grep -c . "$SETTINGS_FILE") settings hold"
            else echo "  ok   the other $(($(grep -c . "$SETTINGS_FILE") - dropped)) settings hold"
            fi
        fi
    else
        echo "  --   nothing recorded: tune, dns and sleep have not run on this TV, or restore cleared it"
    fi

    # A clock far out cannot validate a DNS-over-TLS resolver, and a TV that sets its clock over DNS
    # cannot fix it while Private DNS waits for that resolver: a lock that every setting above survives.
    echo "--- clock and Private DNS ---"
    skew=$(clock_skew) || die "could not read the clock from $DEVICE"
    conn=$(dev dumpsys connectivity) || die "could not read the connectivity state from $DEVICE"
    if ! clock_ok "$skew"; then
        mode=$(dev settings get global private_dns_mode) || die "could not read private_dns_mode from $DEVICE"
        if [ "$mode" = hostname ]; then
            echo "  FAIL the clock is $(skew_words "$skew"), so Private DNS cannot validate — re-run: $0 dns unlock"
        else
            echo "  FAIL the clock is $(skew_words "$skew"): the TV has not set it; check its network"
        fi
        rc=1
    elif printf '%s\n' "$conn" | grep -q 'Private DNS is broken'; then
        echo "  FAIL Private DNS is set and not working: the TV cannot reach its resolver over DNS-over-TLS, or an unlock is minutes old ($0 dns show)"; rc=1
    else
        echo "  ok   the clock is right, and Private DNS is not failing"
    fi

    echo "--- sideloaded apps present ---"
    installed=$(pkg_list '') || exit 1
    while IFS='|' read -r pkg _ _ flag; do
        [ -n "$pkg" ] || continue
        if printf '%s\n' "$installed" | grep -qxF -- "$pkg"; then
            echo "  ok   $pkg"
        elif [ "${flag:-}" != optional ]; then
            echo "  --   $pkg not installed (run: $0 apps)"
        fi
    done <<EOF
$APPS
EOF

    # Where Home goes, not what was set: a preference that Android ignores would pass a launcher the
    # Home button never reaches.
    echo "--- home screen resolves ---"
    home=$(home_resolved) || die "could not read the launcher from $DEVICE"
    pref=$(home_pref) || die "could not read the preferred launcher from $DEVICE"
    ok=0
    for l in $launcher; do
        case "$home" in "$l"/*) ok=1 ;; esac
    done
    if [ "$ok" -eq 1 ]; then
        echo "  ok   $home"
    else
        echo "  FAIL home is '${home:-none}', expected one of: $launcher"; rc=1
    fi
    case $pref in
        ''|"${home%%/*}"/*) ;;
        *) if takes_home "${pref%%/*}"; then
               echo "  ok   ${pref%%/*} takes the Home button over with its accessibility service (Android resolves Home to ${home%%/*})"
           else
               echo "  WARN ${pref%%/*} is set as home, but Home goes to ${home%%/*}"
           fi ;;
    esac

    if [ -n "$DEEP" ]; then
        echo "--- launching media apps (takes over the TV) ---"
        present=''
        for p in $MEDIA_APPS; do
            list=$(pkg_list "$p") || exit 1
            if printf '%s\n' "$list" | grep -qxF -- "$p"; then present="$present $p"; fi
        done
        if [ -z "$present" ]; then echo "  --   none of the known media apps are installed"; fi
        for p in $present; do
            start_pkg "$p" || true
            sleep 4
            if sh_ pidof "$p" >/dev/null 2>&1; then echo "  ok   $p"; else echo "  FAIL $p did not start"; rc=1; fi
            sh_ am force-stop "$p" >/dev/null 2>&1 || true
        done
        sh_ am start -c android.intent.category.HOME -a android.intent.action.MAIN >/dev/null 2>&1 || true
    fi
    return $rc
}

cmd_status() { list=$(pkg_list -d) || exit 1; printf '%s\n' "$list" | sed '/^$/d' | sort; }

# Two independent timers: screen_off_timeout blanks the display, sleep_timeout suspends the
# device. Setting only one leaves the other to cut in first.
cmd_sleep() {
    case "${1:-show}" in
        show)
            for x in "system screen_off_timeout" "secure sleep_timeout"; do
                # shellcheck disable=SC2086  # namespace and key, split on purpose
                v=$(dev settings get $x) || die "could not read ${x#* } from $DEVICE"
                case $v in null) v="not set (the TV's default)" ;; 2147483647) v=never ;; *) v="$v ms" ;; esac
                printf '  %-19s %s\n' "${x#* }" "$v"
            done
            return 0
            ;;
        never) ms=2147483647 ;;
        # Android reads both timers as a 32-bit millisecond count; 0 has no documented meaning.
        *)     valid_minutes "$1" || die "sleep takes 1 to 35791 minutes, never or show"
               ms=$(($1 * 60000)) ;;
    esac
    put_setting system screen_off_timeout "$ms"
    put_setting secure sleep_timeout "$ms"
}

# The TV's clock against this computer's, in seconds, positive when the TV is behind. A clock more
# than SKEW_OK out cannot validate a DNS-over-TLS resolver's certificate.
SKEW_OK=300
clock_skew() {
    _tv_now=$(dev date +%s) || return 1
    case $_tv_now in ''|*[!0-9]*) return 1 ;; esac
    echo $(($(date +%s) - _tv_now))
}
clock_ok() { [ "${1#-}" -le "$SKEW_OK" ]; }
# 9180000 -> "106 days behind"
skew_words() {
    _s=$1; _way=behind
    if [ "$_s" -lt 0 ]; then _s=$((0 - _s)); _way=ahead; fi
    if [ "$_s" -ge 172800 ]; then echo "$((_s / 86400)) days $_way"
    elif [ "$_s" -ge 7200 ]; then echo "$((_s / 3600)) hours $_way"
    else echo "$((_s / 60)) minutes $_way"
    fi
}

# Fire OS hides the Private DNS menu but the Android resolver still honours the setting, which
# makes DNS-over-TLS the only on-device way to block an OTA client that cannot be disabled.
# A hostname is also what can lock a TV out of DNS. Fire OS sets its clock with a lookup through the
# same resolver, and after a power cut the clock starts at the firmware's build date: measured on a
# Fire TV Stick 4K Max on Fire OS 8.1.8.2, which keeps no time without power, and a stick on a TV's or
# a projector's USB port loses power whenever that goes to standby. Once the resolver's certificate is
# newer than the build, which blocking updates keeps old, the TV can neither validate the resolver nor
# set the clock that would let it.
cmd_dns() {
    case "${1:-show}" in
        show)
            mode=$(dev settings get global private_dns_mode) || die "could not read private_dns_mode from $DEVICE"
            host=$(dev settings get global private_dns_specifier) || die "could not read private_dns_specifier from $DEVICE"
            case $mode in null) mode="not set (Android's default, opportunistic)" ;; esac
            if skew=$(clock_skew); then
                if clock_ok "$skew"; then clock=right; else clock="$(skew_words "$skew") of this computer's"; fi
            else
                clock="could not be read"
            fi
            printf '  %-9s %s\n' mode "$mode" host "$host" clock "$clock"
            conn=$(dev dumpsys connectivity) || die "could not read the connectivity state from $DEVICE"
            printf '%s\n' "$conn" | grep -oE 'UsePrivateDns: [a-z]+|ValidatedPrivateDnsAddresses: \[[^]]*\]|Private DNS is broken' | sort -u | sed 's/^/  /' || true
            ;;
        off)
            put_setting global private_dns_mode off
            ;;
        # Android's own default: DNS-over-TLS whenever the network's resolver offers it.
        auto)
            put_setting global private_dns_mode opportunistic
            ;;
        unlock)
            dns_unlock
            ;;
        *)
            is_host "$1" || die "Private DNS needs a hostname such as dns.example.com, not '$1'"
            if [ "$clock_needs_dns" = yes ]; then
                built=$(dev getprop ro.build.date) || die "could not read the firmware's build date from $DEVICE"
                [ -n "$FORCE" ] || die "Private DNS on a hostname can lock this TV out of DNS: it sets its clock over DNS, and after losing power its clock starts at the firmware's build date (${built:-not readable}). Once $1's certificate is newer than that, the TV can neither look anything up nor fix the clock. Filter at the router and use '$0 dns off'; or add --force, and run '$0 dns unlock' when it says No internet after losing power"
                echo "WARN this TV sets its clock over DNS: when it says No internet after losing power, run '$0 dns unlock' (--force)" >&2
            fi
            put_setting global private_dns_specifier "$1"
            put_setting global private_dns_mode hostname
            ;;
    esac
}

# The way out of that lock: on opportunistic the TV looks names up through the network's resolver,
# sets its clock within seconds, and the hostname validates once it is back. The run ends with the
# setting it found, so nothing is recorded; a clock that will not come right leaves the TV on
# opportunistic, where it works, instead of locked again.
dns_unlock() {
    mode=$(dev settings get global private_dns_mode) || die "could not read private_dns_mode from $DEVICE"
    host=$(dev settings get global private_dns_specifier) || die "could not read private_dns_specifier from $DEVICE"
    skew=$(clock_skew) || die "could not read the clock from $DEVICE"
    if [ "$mode" != hostname ]; then
        echo "  Private DNS is '$mode', not a hostname: nothing to unlock"; return 0
    fi
    if clock_ok "$skew"; then
        conn=$(dev dumpsys connectivity) || die "could not read the connectivity state from $DEVICE"
        if printf '%s\n' "$conn" | grep -q 'Private DNS is broken'; then
            echo "  the clock is right, and Private DNS on $host is still marked broken. Android tries it again"
            echo "  with a back-off, for some minutes after an unlock; if it stays broken, the TV cannot reach it"
            echo "  over DNS-over-TLS (port 853), and docs/homelab.md has the router's side"
        else
            echo "  the clock is right: nothing to unlock"
        fi
        return 0
    fi
    echo "  the clock is $(skew_words "$skew"): Private DNS on $host cannot validate"
    if [ -n "$DRY_RUN" ]; then
        echo "  would switch Private DNS to opportunistic until the clock is right, then back to $host"; return 0
    fi
    out=$(sh_ settings put global private_dns_mode opportunistic 2>&1) && rc=0 || rc=$?
    [ "$rc" -eq 0 ] || die "could not switch Private DNS to opportunistic: $(reason "$out" "$rc")"
    waited=0
    while ! clock_ok "$skew"; do
        [ "$waited" -lt "$ADB_TIMEOUT" ] || die "the clock did not come right within ${ADB_TIMEOUT}s on the network's resolver. Private DNS is left on opportunistic, which works: run '$0 dns unlock' again later, or '$0 dns $host --force' to go back"
        sleep 2; waited=$((waited + 2))
        if s=$(clock_skew); then skew=$s; fi
    done
    out=$(sh_ settings put global private_dns_mode hostname 2>&1) && rc=0 || rc=$?
    [ "$rc" -eq 0 ] || die "the clock is right, but Private DNS could not go back to $host ($(reason "$out" "$rc")): it is on opportunistic; run '$0 dns $host --force'"
    echo "  the clock came right after ${waited}s; Private DNS is back on $host"
    echo "  Android tries the resolver again with a back-off, so No internet can take a few minutes to clear: '$0 dns show'"
}

# Google TV has no menu for changing the launcher; the package manager does it without root.
cmd_home() {
    case "${1:-show}" in
        show)
            now=$(home_resolved) || die "could not read the launcher from $DEVICE"
            pref=$(home_pref) || die "could not read the preferred launcher from $DEVICE"
            echo "$now"
            case $pref in
                ''|"${now%%/*}"/*) ;;
                *) if takes_home "${pref%%/*}"; then
                       echo "note: ${pref%%/*} takes the Home button over with its accessibility service; Android itself resolves Home to the launcher above" >&2
                   else
                       echo "note: ${pref%%/*} is set as home, but Android sends Home to the launcher above" >&2
                   fi ;;
            esac ;;
        *)
            is_pkg "$1" || die "not a package name: '$1'"
            list=$(dev 'cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.HOME --user 0') \
                || die "could not list the launchers on $DEVICE"
            comp=$(printf '%s\n' "$list" | awk -v p="$1/" 'index($1, p) == 1 {print $1; exit}')
            [ -n "$comp" ] || die "$1 is not installed or has no HOME activity"
            # The name comes from the TV, so it is checked and quoted like anything else sent back.
            is_component "$comp" || die "$1 has a HOME activity whose name this tool will not send to the TV's shell: '$comp'"
            if [ -n "$DRY_RUN" ]; then echo "  would set home to $comp"; return 0; fi
            # The launcher it replaces is kept for restore, the first time only.
            if [ ! -s "$STATE/home.txt" ]; then
                was=$(home_activity) || die "could not read the current launcher from $DEVICE"
                is_component "$was" || die "the current launcher '$was' is not a component name this tool can record"
                echo "$was" > "$STATE/home.txt"
            fi
            sh_ cmd package set-home-activity "$(q "$comp")" --user 0 >/dev/null 2>&1 || die "could not set $comp as home"
            echo "home = $comp"
            # set-home-activity prints Success either way, so ask where Home goes now.
            now=$(home_resolved) || die "could not read the launcher from $DEVICE"
            case $now in
                "$1"/*) ;;
                *) echo "note: Home still goes to ${now:-nothing}; Android ignores this setting while a launcher with a higher HOME priority is enabled. Some launchers take the Home button over themselves: see the device README" >&2 ;;
            esac
            ;;
    esac
}

# ADB left on — classic TCP 5555 above all, which is unencrypted and advertised over mDNS — lets
# anything on the network that gets past the authorisation prompt run commands on the TV. This turns
# it off; the connection goes with it. A reboot is no substitute: the Sharp's port 5555, opened with
# 'adb tcpip', answered again 37 seconds after a reboot.
cmd_adb_off() {
    if [ -n "$DRY_RUN" ]; then echo "  would turn off ADB debugging (adb_enabled, adb_wifi_enabled)"; return 0; fi
    sh_ 'settings put global adb_wifi_enabled 0; settings put global adb_enabled 0' >/dev/null 2>&1 || true
    if alive; then
        die "$DEVICE still answers; turn off USB/ADB debugging and wireless debugging under Developer options"
    fi
    echo "ADB debugging is off. Turn it back on under Developer options to use this tool again."
}

# F-Droid ships no LEANBACK_LAUNCHER icon, so it never appears on a TV home screen.
cmd_launch() {
    start_pkg "$1" || die "could not start $1"
    echo "started $1"
}

usage() {
    cat <<EOF
usage: $(basename "$0") [options] <command> [arguments]

  info                  device summary
  backup                snapshot which packages are already disabled
  debloat [tiers...]    disable packages (default tiers come from the profile)
  restore [--apps]      undo this tool: packages, settings and launcher; --apps also removes its sideloads
  tune                  apply the profile's settings.conf, trim caches ('perf' is an old name)
  apps [package...]     sideload the profile's apps.conf (checksum-pinned); optional ones by name
  apps status           each app in apps.conf: the version installed, and its pin
  verify                DRM props, protected packages, drift, the clock, launcher
  status                list currently disabled packages
  launch <package>      start an app that has no home-screen icon (e.g. F-Droid)
  home [package|show]   show or set the launcher
  dns [host|off|auto|show]    Private DNS: a DNS-over-TLS hostname, off, or Android's default
  dns unlock            a TV whose clock went back after losing power, locked out by its Private DNS hostname
  sleep [minutes|never|show]  display-off and device-sleep timers, both at once
  adb-off               turn off ADB debugging when you are done (this tool cannot reach the TV after)

options, anywhere on the line:
  --device <profile>    use devices/<profile> instead of matching the TV's model
  --deep                verify: also launch each installed media app (takes over the TV)
  --new-device          start a separate record for a second TV of the same model
  --force               change a TV that is not the device its profile was built for; dns: set a hostname
                        on a TV that sets its clock over DNS, which can lock it out (see dns unlock)
  --upgrade             apps: install the pins over the versions installed (Play Store apps are left to the store)
  --dry-run             show what a command would change; nothing on the TV or in its state changes
  -h, --help            this text; never touches the TV
  --version             print the version

profiles: $(profiles)
state: $STATE_ROOT/<profile>/<serial>/
env: DEVICE           ip:port or serial (auto-detected when exactly one is attached or on mDNS)
     ADB              path to adb
     TWEAK_PROFILE    same as --device
     TWEAK_STATE      where the per-TV state lives (default above)
     TWEAK_CONF       another packages.conf
     TWEAK_MEDIA_APPS replace the profile's media_apps
     TWEAK_TIMEOUT    seconds before an adb call, or the wait for the TV's debugging prompt, is given up (default 60)
EOF
}

# Sourcing with TWEAK_LIB=1 loads the functions without dispatching, for test.sh.
if [ -n "${TWEAK_LIB:-}" ]; then return 0; fi

# Options may sit anywhere, and asking for help never reaches the TV: taken as an argument,
# `dns --help` would set the Private DNS hostname to "--help".
cmd=; args=; DEEP=
while [ $# -gt 0 ]; do
    case $1 in
        -h|--help) usage; exit 0 ;;
        --version) echo "tweak $VERSION"; exit 0 ;;
        --device)  [ $# -ge 2 ] || usage_error "--device needs a profile name"; PROFILE=$2; shift ;;
        --device=*) PROFILE=${1#--device=} ;;
        --deep)    DEEP=1 ;;
        --new-device) NEW_DEVICE=1 ;;
        --force)   FORCE=1 ;;
        --dry-run) DRY_RUN=1 ;;
        --apps)    WITH_APPS=1 ;;
        --upgrade) UPGRADE=1 ;;
        -*)        usage_error "unknown option '$1'" ;;
        *)  if [ -z "$cmd" ]; then cmd=$1
            elif is_tok "$1"; then args="$args $1"
            else usage_error "invalid argument '$1'"
            fi ;;
    esac
    shift
done
[ -n "$cmd" ] || { usage >&2; exit 2; }
if [ -n "$PROFILE" ] && ! is_profile "$PROFILE"; then usage_error "invalid profile name '$PROFILE'"; fi
if [ -n "$DEEP" ] && [ "$cmd" != verify ]; then usage_error "--deep only applies to verify"; fi
if [ -n "$WITH_APPS" ] && [ "$cmd" != restore ]; then usage_error "--apps only applies to restore"; fi
if [ -n "$UPGRADE" ] && [ "$cmd" != apps ]; then usage_error "--upgrade only applies to apps"; fi
case $DRY_RUN:$cmd in
    1:info|1:verify|1:status|1:launch|1:help) usage_error "--dry-run applies to commands that change something" ;;
esac
# shellcheck disable=SC2086  # every argument passed is_tok: no spaces, no glob characters
set -- $args
# Arguments are checked here, before connecting, so a typo costs nothing on the TV.
case $cmd in
    help) usage; exit 0 ;;
    info|backup|restore|tune|perf|verify|status|adb-off)
        [ $# -eq 0 ] || usage_error "$cmd takes no arguments" ;;
    apps)
        if [ "${1:-}" = status ]; then
            [ $# -eq 1 ] || usage_error "apps status takes nothing else"
            [ -z "$DRY_RUN" ] || usage_error "--dry-run applies to commands that change something"
            [ -z "$UPGRADE" ] || usage_error "--upgrade only applies to apps"
            cmd=apps-status; shift
        else
            for p in "$@"; do is_pkg "$p" || usage_error "apps takes package names from apps.conf, or status"; done
        fi ;;
    debloat) ;;
    launch)
        if [ $# -ne 1 ] || ! is_pkg "$1"; then usage_error "launch takes one package name"; fi ;;
    home)
        if [ $# -gt 1 ] || { [ "${1:-show}" != show ] && ! is_pkg "$1"; }; then
            usage_error "home takes a package name, or show"
        fi ;;
    dns)
        [ $# -le 1 ] || usage_error "dns takes one hostname, off, auto, unlock or show"
        case ${1:-show} in
            show|off|auto|unlock) ;;
            *) is_host "$1" || usage_error "Private DNS needs a hostname such as dns.example.com, not '$1'" ;;
        esac ;;
    sleep)
        [ $# -le 1 ] || usage_error "sleep takes 1 to 35791 minutes, never or show"
        case ${1:-show} in
            show|never) ;;
            *) valid_minutes "$1" || usage_error "sleep takes 1 to 35791 minutes, never or show" ;;
        esac ;;
    *) usage_error "unknown command '$cmd'" ;;
esac
connect; load_profile; load_state
trap on_exit EXIT
trap 'exit 130' INT TERM HUP
case $cmd in
    info|verify|status|launch|apps-status) ;;
    *)  check_known
        case $cmd in restore|backup|adb-off) ;; *) check_model ;; esac
        if [ -n "$DRY_RUN" ]; then
            echo "dry run: nothing on the TV or in $STATE changes"
        else
            mkdir -p "$STATE"; LOGGING=1
            log "$cmd$args — tweak $VERSION, $BUILD"
            echo "state: $STATE"
        fi ;;
esac
"cmd_$(printf '%s' "$cmd" | tr - _)" "$@"
