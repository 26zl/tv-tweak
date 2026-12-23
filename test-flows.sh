#!/bin/sh
# Flow tests: drive tweak.sh end to end against a simulated TV. No device, network or root required.
# A fake adb hands every `adb shell` command line to a shell, joined with spaces exactly as the real
# client does, and fake pm/settings/getprop/cmd/dumpsys keep the TV's state in files.
set -eu
cd "$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
ROOT=$(pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

fail=0
t() {
    if [ "$2" = "$3" ]; then
        echo "ok   $1"
    else
        echo "FAIL $1"; echo "       expected: [$2]"; echo "       actual:   [$3]"; fail=1
    fi
}

# --- the simulated TV ---------------------------------------------------------------------------
mkdir -p "$T/bin" "$T/dev"
cat > "$T/bin/adb" <<'EOF'
#!/bin/sh
# One simulated TV whose state lives in $FAKE_TV; its shell commands live in $FAKE_DEV.
S=$FAKE_TV
if [ "$1" = -s ]; then shift 2; fi
case $1 in
    devices) echo 'List of devices attached'
             if [ -s "$S/unauthorised" ]; then printf '127.0.0.1:5555\tunauthorized\n'
             elif [ ! -e "$S/unplugged" ]; then printf '127.0.0.1:5555\tdevice\n'
             fi ;;
    mdns) ;;
    disconnect) echo "$2" >> "$S/disconnects" ;;
    # no_route: what macOS answers a program it keeps off the local network. unauthorised: a TV that
    # does not know this computer's key; the file holds how many shell calls it turns away before
    # somebody accepts the prompt on its screen.
    connect) if [ -e "$S/no_route" ]; then echo "failed to connect to '$2': No route to host"
             elif [ -s "$S/unauthorised" ]; then echo "failed to authenticate to $2"
             else echo "already connected to $2"
             fi ;;
    shell)
        shift
        n=$(( $(cat "$S/calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$S/calls"
        if [ -s "$S/unauthorised" ]; then
            left=$(( $(cat "$S/unauthorised") - 1 ))
            if [ "$left" -gt 0 ]; then echo "$left" > "$S/unauthorised"; else rm -f "$S/unauthorised"; fi
            echo 'error: device unauthorized.' >&2; exit 1
        fi
        if [ -e "$S/unplugged" ] || [ -e "$S/no_route" ] || [ "$(cat "$S/settings/global/adb_enabled" 2>/dev/null)" = 0 ] \
            || { [ -e "$S/offline_after" ] && [ "$n" -gt "$(cat "$S/offline_after")" ]; }; then
            echo "error: device '127.0.0.1:5555' not found" >&2; exit 1
        fi
        if [ -s "$S/hang_on" ]; then case "$*" in *"$(cat "$S/hang_on")"*) exec sleep 10 ;; esac; fi
        PATH="$FAKE_DEV:$PATH" exec sh -c "$*" </dev/null ;;
    install)
        shift; while [ "${1#-}" != "$1" ]; do shift; done
        pkg=$(sed -n 's/^pkg://p' "$1")
        [ -n "$pkg" ] || { echo 'Failure [INSTALL_PARSE_FAILED_NOT_APK]'; exit 1; }
        grep -qxF "$pkg" "$S/installed" || echo "$pkg" >> "$S/installed"
        grep -qxF "$pkg" "$S/thirdparty" || echo "$pkg" >> "$S/thirdparty"
        echo Success ;;
    # As with the real adb, an app that is not installed fails rather than passing as a no-op.
    uninstall)
        grep -qxF -- "$2" "$S/installed" || { echo 'Failure [DELETE_FAILED_INTERNAL_ERROR]'; exit 1; }
        for f in installed thirdparty; do grep -vxF "$2" "$S/$f" > "$S/$f.tmp" || true; mv "$S/$f.tmp" "$S/$f"; done
        echo Success ;;
    *) echo "fake adb: unsupported: $*" >&2; exit 1 ;;
esac
EOF
cat > "$T/dev/getprop" <<'EOF'
#!/bin/sh
sed -n "s/^$1=//p" "$FAKE_TV/props"
EOF
cat > "$T/dev/pm" <<'EOF'
#!/bin/sh
S=$FAKE_TV
case $1 in
    list)
        shift; shift
        case ${1:-} in
            -d) if [ -e "$S/fail_list_disabled" ]; then
                    echo 'Error: Could not access the Package Manager. Is the system running?' >&2; exit 1
                fi
                sed 's/^/package:/' "$S/disabled" ;;
            -3) sed 's/^/package:/' "$S/thirdparty" ;;
            '') sed 's/^/package:/' "$S/installed" ;;
            *)  grep -F -- "$1" "$S/installed" | sed 's/^/package:/' ;;
        esac ;;
    disable-user|enable)
        verb=$1; shift; if [ "$1" = --user ]; then shift 2; fi; p=$1
        if ! grep -qxF -- "$p" "$S/installed"; then
            echo "Exception occurred while executing '$verb':" >&2
            echo "java.lang.IllegalArgumentException: Unknown package: $p" >&2; exit 255
        fi
        if [ "$verb" = disable-user ] && grep -qxF -- "$p" "$S/protected"; then
            echo "Exception occurred while executing 'disable-user':" >&2
            echo "java.lang.SecurityException: Cannot disable a protected package: $p" >&2; exit 255
        fi
        if [ "$verb" = enable ] && grep -qxF -- "$p" "$S/fail_enable" 2>/dev/null; then
            echo 'Error: simulated failure' >&2; exit 255
        fi
        grep -vxF -- "$p" "$S/disabled" > "$S/disabled.tmp" || true
        mv "$S/disabled.tmp" "$S/disabled"
        if [ "$verb" = disable-user ]; then
            echo "$p" >> "$S/disabled"; echo "Package $p new state: disabled-user"
            # disable_then_drop: the disable lands, and the connection goes before its answer.
            if grep -qxF -- "$p" "$S/disable_then_drop" 2>/dev/null; then touch "$S/unplugged"; echo 'error: closed' >&2; exit 1; fi
        else
            echo "Package $p new state: enabled"
        fi ;;
    trim-caches) ;;
    *) echo "pm: unknown command $1" >&2; exit 1 ;;
esac
EOF
cat > "$T/dev/settings" <<'EOF'
#!/bin/sh
S=$FAKE_TV
f=$S/settings/$2/$3
case $1 in
    get) if [ -f "$f" ]; then cat "$f"; else echo null; fi ;;
    put) if grep -qxF -- "$3" "$S/fail_put" 2>/dev/null; then echo 'simulated failure' >&2; exit 1; fi
         mkdir -p "$S/settings/$2"; printf '%s\n' "$4" > "$f"
         # Off its hostname, Private DNS falls back to the network's resolver, and the TV finds its time
         # server and sets its clock; clock_stuck is a TV whose network does not let it.
         if [ "$3" = private_dns_mode ] && [ "$4" != hostname ] && [ ! -e "$S/clock_stuck" ]; then rm -f "$S/clock_behind"; fi
         if grep -qxF -- "$3" "$S/put_then_drop" 2>/dev/null; then echo 'error: closed' >&2; exit 1; fi ;;
    delete) rm -f "$f"; echo 'Deleted 1 rows' ;;
    *) exit 1 ;;
esac
EOF
cat > "$T/dev/cmd" <<'EOF'
#!/bin/sh
S=$FAKE_TV
case $2 in
    # The stock launcher's higher HOME priority wins over a preference, as on Fire OS and Google TV,
    # unless home_follows says this TV's launchers tie.
    resolve-activity) echo 'priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=false'
                      if [ -e "$S/home_follows" ] && [ -s "$S/home" ]; then cat "$S/home"; else cat "$S/stock_home"; fi ;;
    query-activities) cat "$S/home_candidates" ;;
    set-home-activity) echo "$3" > "$S/home"; echo Success ;;
    *) exit 1 ;;
esac
EOF
cat > "$T/dev/dumpsys" <<'EOF'
#!/bin/sh
S=$FAKE_TV
case $1 in
    package)
        # dumpsys package <name>: the installed version, from $S/versions (<package> <version>), as apps status reads it
        if [ -n "${2:-}" ] && grep -qxF -- "$2" "$S/installed"; then
            echo "    versionName=$(awk -v p="$2" '$1 == p {print $2}' "$S/versions" 2>/dev/null)"
        fi
        if [ -s "$S/home" ]; then
            printf '<preferred-activities>\n<item name="%s" match="100000" set="1">\n' "$(cat "$S/home")"
            printf '<cat name="android.intent.category.HOME" />\n</item>\n</preferred-activities>\n'
        else
            echo '<preferred-activities />'
        fi ;;
    # A hostname that cannot validate, because the clock is out, is what Android calls broken.
    connectivity)
        if [ "$(cat "$S/settings/global/private_dns_mode" 2>/dev/null)" = hostname ]; then
            echo 'UsePrivateDns: true'
            if [ -s "$S/clock_behind" ]; then echo 'Capabilities: INTERNET&NOT_METERED Private DNS is broken'; fi
        else
            echo 'UsePrivateDns: false'
        fi ;;
esac
EOF
# The TV's clock: this computer's, less the seconds in clock_behind, as after a power cut.
cat > "$T/dev/date" <<'EOF'
#!/bin/sh
if [ "${1:-}" = +%s ]; then echo $(($(/bin/date +%s) - $(cat "$FAKE_TV/clock_behind" 2>/dev/null || echo 0))); else exec /bin/date "$@"; fi
EOF
cat > "$T/dev/monkey" <<'EOF'
#!/bin/sh
grep -qxF -- "$2" "$FAKE_TV/installed" && echo 'Events injected: 1'
EOF
cat > "$T/dev/reboot" <<'EOF'
#!/bin/sh
echo reboot >> "$FAKE_TV/reboots"
EOF
printf '#!/bin/sh\nexit 0\n' > "$T/dev/am"
printf '#!/bin/sh\necho 4242\n' > "$T/dev/pidof"
chmod +x "$T/bin/adb" "$T/dev"/*

# tv <name> [profile]: a fresh simulated Fire TV Stick 4K Max built from the profile's own lists.
tv() {
    # Not P, which the tests use for a scratch profile they edit: with P set here, an edit made after
    # tv would land in the clone's own devices/.
    S=$T/tv-$1; src=$ROOT/devices/${2:-firetv-stick-4k-max-2023}
    rm -rf "$S"; mkdir -p "$S/settings/global" "$S/settings/secure" "$S/settings/system"
    {
        awk '$1 !~ /^#/ && NF >= 2 {print $2}' "$src/packages.conf"
        grep -v '^#' "$src/keep.conf"
        printf 'com.example.userapp\ncom.example.userdisabled\n'
    } | sort -u > "$S/installed"
    awk '$1 == "blocked" {print $2}' "$src/packages.conf" > "$S/protected"
    printf 'com.amazon.dummy.music\ncom.example.userdisabled\n' > "$S/disabled"
    : > "$S/thirdparty"
    cat > "$S/props" <<PROPS
ro.product.model=AFTKRT
ro.product.device=karat
ro.serialno=FAKESERIAL0001
ro.build.version.release=11
ro.build.fingerprint=Amazon/karat/karat:11/PS8180/0000:user/amz-p,release-keys
ro.build.version.security_patch=2025-03-05
init.svc.drm=running
init.svc.mediadrm=running
ro.vendor.amzn_drm.widevine=yes
ro.vendor.amzn_drm.playready=yes
ro.vendor.amzn_drm.hdcp1=yes
PROPS
    echo 1.0 > "$S/settings/global/window_animation_scale"
    echo 1.0 > "$S/settings/global/transition_animation_scale"
    echo 3 > "$S/settings/secure/location_mode"
    echo com.amazon.tv.launcher/.ui.HomeActivity_vNext > "$S/stock_home"
    cp "$S/stock_home" "$S/home_candidates"
}
# run <tv> <args...>: tweak.sh against that TV, with its own state directory; `TWEAK_SH=<script> run`
# uses another script for that call. macOS's /bin/sh keeps an assignment made in front of a function
# call after it returns, which would leave every later test on the scratch copy, so run clears TWEAK_SH.
run() {
    s=$1; shift
    script=${TWEAK_SH:-$ROOT/tweak.sh}; unset TWEAK_SH
    FAKE_TV=$T/tv-$s FAKE_DEV=$T/dev ADB=$T/bin/adb DEVICE=127.0.0.1:5555 \
        TWEAK_STATE=$T/state-$s sh "$script" "$@"
}
# copy <name>: a scratch checkout to edit profiles in; use it with TWEAK_SH=$T/<name>/tweak.sh.
copy() { rm -rf "${T:?}/$1"; mkdir "$T/$1"; cp "$ROOT/tweak.sh" "$T/$1/"; cp -R "$ROOT/devices" "$T/$1/"; }
rc() { if run "$@" >/dev/null 2>&1; then echo 0; else echo $?; fi; }
disabled() { sort "$T/tv-$1/disabled" | tr '\n' ' ' | sed 's/ $//'; }
setting() { f=$T/tv-$1/settings/$2/$3; if [ -f "$f" ]; then cat "$f"; else echo null; fi; }
state() { echo "$T/state-$1/firetv-stick-4k-max-2023/FAKESERIAL${2:-0001}"; }

# --- flows -----------------------------------------------------------------------------------------
tv rt; before=$(disabled rt)
t "verify passes on an untouched TV" 0 "$(rc rt verify)"
t "debloat succeeds" 0 "$(rc rt debloat)"
t "tune succeeds" 0 "$(rc rt tune)"
t "verify passes after debloat and tune" 0 "$(rc rt verify)"
t "debloat records only what it changed" "no" \
  "$(grep -qx com.amazon.dummy.music "$(state rt)/applied.txt" && echo yes || echo no)"
run rt tune >/dev/null
t "re-running tune keeps the first original" "'1.0'" \
  "$(awk '$2 == "window_animation_scale" {print $4}' "$(state rt)/settings.txt")"
t "restore succeeds" 0 "$(rc rt restore)"
t "restore brings back the disabled set" "$before" "$(disabled rt)"
t "restore brings back location_mode" 3 "$(setting rt secure location_mode)"
t "restore unsets what was unset" null "$(setting rt global animator_duration_scale)"
t "verify after a clean restore reports no drift" 0 "$(rc rt verify)"

tv other; run other backup >/dev/null
sed 's/FAKESERIAL0001/FAKESERIAL0002/' "$T/tv-other/props" > "$T/props.tmp" && mv "$T/props.tmp" "$T/tv-other/props"
t "a TV with another serial is refused" 1 "$(rc other debloat)"

tv auto
t "an auto-detected device is named" "using 127.0.0.1:5555 (the only device adb lists)" \
  "$(FAKE_TV=$T/tv-auto FAKE_DEV=$T/dev ADB=$T/bin/adb TWEAK_STATE=$T/state-auto sh "$ROOT/tweak.sh" status 2>&1 >/dev/null | head -1)"

tv gone; touch "$T/tv-gone/unplugged"
t "no device is an error" 1 "$(rc gone verify)"
tv nr; touch "$T/tv-nr/no_route"
case $(uname -s) in Darwin) want="Local Network privacy" ;; *) want="no shell on" ;; esac
t "a TV adb cannot reach says why, Local Network privacy on macOS" "yes" \
  "$(run nr verify 2>&1 | grep -q "$want" && echo yes || echo no)"

# A TV that does not know this computer's key, or has forgotten it after a week unused, asks on its
# screen. The run waits on that connection for the answer: three quick retries, each with a disconnect,
# would end it before anybody could reach the remote.
tv au; echo 2 > "$T/tv-au/unauthorised"
out=$(FAKE_TV=$T/tv-au FAKE_DEV=$T/dev ADB=$T/bin/adb TWEAK_STATE=$T/state-au sh "$ROOT/tweak.sh" verify 2>&1 >/dev/null) && r=0 || r=$?
t "a TV that wants authorising is found, and waited on until the prompt is accepted" "0 yes kept" \
  "$r $(echo "$out" | grep -q 'accept the debugging prompt' && echo yes || echo no) $([ -e "$T/tv-au/disconnects" ] && echo dropped || echo kept)"
tv au2; echo 99 > "$T/tv-au2/unauthorised"
out=$(TWEAK_TIMEOUT=2 run au2 verify 2>&1) && r=0 || r=$?
t "... and when nobody accepts it, the error says so and the next run starts on a fresh connection" "1 yes dropped" \
  "$r $(echo "$out" | grep -q 'error: 127.0.0.1:5555 has not authorised this computer' && echo yes || echo no) $([ -s "$T/tv-au2/disconnects" ] && echo dropped || echo kept)"

# Asking for help, or making a typo, never reaches the TV.
tv args
for c in dns tune restore apps debloat; do
    t "'$c --help' prints usage and exits 0" 0 "$(rc args "$c" --help)"
done
t "... and changed nothing on the TV" "null 1.0" \
  "$(setting args global private_dns_specifier) $(setting args global window_animation_scale)"
t "--version needs no device" "tweak 0.1.0" "$(run gone --version)"
t "an unknown command exits 2" 2 "$(rc args resotre)"
t "... and says so on stderr only" "error: unknown command 'resotre'|" \
  "$(run args resotre 2>&1 >/dev/null | head -1)|$(run args resotre 2>/dev/null)"
t "no command exits 2" 2 "$(rc args)"
t "--device after the command is honoured" 1 "$(rc args verify --device no-such-profile)"
t "a profile name is a name, not a path" 2 "$(rc args --device ../../tmp verify)"
t "an unknown tier is refused" 1 "$(rc args debloat alexaa)"
t "... before anything is disabled" "$(disabled gone)" "$(disabled args)"
t "dns refuses shell syntax" 2 "$(rc args dns 'dns.example;reboot')"
t "... and the TV never ran it" none "$(cat "$T/tv-args/reboots" 2>/dev/null || echo none)"
t "dns refuses an IP address" 2 "$(rc args dns 1.1.1.1)"
t "dns refuses a name without a dot" 2 "$(rc args dns example)"
# A Fire TV keeps no time without power, and a hostname can then lock it out of DNS: it takes --force.
t "dns refuses a hostname on a TV that sets its clock over DNS" "1 null" \
  "$(rc args dns dns.example.com) $(setting args global private_dns_mode)"
t "... says why and what to do instead" "yes" \
  "$(run args dns dns.example.com 2>&1 | grep -q 'lock this TV out of DNS.*dns off.*dns unlock' && echo yes || echo no)"
t "... and sets it with --force, warning of the lock" "0 dns.example.com hostname yes" \
  "$(rc args dns dns.example.com --force) $(setting args global private_dns_specifier) $(setting args global private_dns_mode) $(run args dns dns.example.com --force 2>&1 >/dev/null | grep -q 'WARN.*dns unlock' && echo yes || echo no)"
t "dns auto restores Android's default mode" "0 opportunistic" \
  "$(rc args dns auto) $(setting args global private_dns_mode)"
t "launch refuses shell syntax" 2 "$(rc args launch 'x;reboot')"
t "sleep refuses 0" 2 "$(rc args sleep 0)"
t "sleep refuses more than fits in 32-bit milliseconds" 2 "$(rc args sleep 35792)"
t "sleep takes minutes" "0 1800000" "$(rc args sleep 30) $(setting args system screen_off_timeout)"

# restore keeps what it could not undo, and says so.
tv pf; run pf debloat >/dev/null 2>&1; run pf tune >/dev/null 2>&1
echo com.amazon.tv.acr > "$T/tv-pf/fail_enable"; echo location_mode > "$T/tv-pf/fail_put"
t "restore exits 1 when an entry fails" 1 "$(rc pf restore)"
t "... keeps the package it could not re-enable" "com.amazon.tv.acr" "$(cat "$(state pf)/applied.txt")"
t "... keeps the setting it could not restore" "secure location_mode 0 '3'" "$(cat "$(state pf)/settings.txt")"
t "... and verify still accounts for it" "yes" \
  "$(run pf verify 2>/dev/null | grep -q 'all 1 still disabled' && echo yes || echo no)"
rm "$T/tv-pf/fail_enable" "$T/tv-pf/fail_put"
t "a second restore finishes the job" "0 3" "$(rc pf restore) $(setting pf secure location_mode)"
t "... and leaves nothing recorded" "none" "$(ls "$(state pf)/applied.txt" "$(state pf)/settings.txt" 2>/dev/null || echo none)"

tv drop; run drop debloat >/dev/null 2>&1; run drop tune >/dev/null 2>&1
echo $(( $(cat "$T/tv-drop/calls") + 12 )) > "$T/tv-drop/offline_after"
t "a TV that drops off mid-restore stops it with exit 1" 1 "$(rc drop restore)"
t "... and the rest stays recorded" "yes yes" \
  "$([ -s "$(state drop)/applied.txt" ] && echo yes) $([ -s "$(state drop)/settings.txt" ] && echo yes)"
rm "$T/tv-drop/offline_after"
t "... so restore can finish later" "0 $(disabled rt)" "$(rc drop restore) $(disabled drop)"
# A disable that lands as the connection goes is recorded too: the next run finds the package off,
# and would take it for one the owner disabled.
tv dd; echo com.amazon.tv.acr > "$T/tv-dd/disable_then_drop"
t "a TV that drops off mid-debloat stops it with exit 1" 1 "$(rc dd debloat)"
rm "$T/tv-dd/unplugged" "$T/tv-dd/disable_then_drop"; run dd debloat >/dev/null 2>&1
t "... and restore still undoes the disable that landed as it went" "0 $(disabled rt)" "$(rc dd restore) $(disabled dd)"

tv so; run so tune >/dev/null 2>&1; run so dns dns.example.com --force >/dev/null 2>&1; run so sleep never >/dev/null 2>&1
t "restore rolls settings back when no package was recorded" 0 "$(rc so restore)"
t "... location, DNS and timers" "3 null null" \
  "$(setting so secure location_mode) $(setting so global private_dns_mode) $(setting so system screen_off_timeout)"
tv allon; awk '$1 ~ /^(ads|promo|ota|cruft)$/ {print $2}' "$ROOT/devices/firetv-stick-4k-max-2023/packages.conf" >> "$T/tv-allon/disabled"
run allon debloat >/dev/null 2>&1; run allon tune >/dev/null 2>&1
t "restore works after a debloat that found everything already off" "0 3" \
  "$(rc allon restore) $(setting allon secure location_mode)"
# A package that a firmware update has removed since cannot be re-enabled, and need not be.
tv fwrm; run fwrm debloat >/dev/null 2>&1; p=$(head -1 "$(state fwrm)/applied.txt")
for f in installed disabled; do grep -vx "$p" "$T/tv-fwrm/$f" > "$T/tv-fwrm/$f.new"; mv "$T/tv-fwrm/$f.new" "$T/tv-fwrm/$f"; done
out=$(run fwrm restore 2>&1) && r=0 || r=$?
t "restore passes over a package no longer on the TV, says so, and finishes" "0 yes none" \
  "$r $(echo "$out" | grep -q "^  gone  *$p: no longer on the TV" && echo yes || echo no) $(ls "$(state fwrm)/applied.txt" 2>/dev/null || echo none)"

# A read that fails is an error, never an empty answer.
tv rd; echo com.amazon.firebat >> "$T/tv-rd/disabled"; touch "$T/tv-rd/fail_list_disabled"
t "verify fails when the disabled list cannot be read" 1 "$(rc rd verify)"
t "backup refuses to record an unreadable list" "1 none" "$(rc rd backup) $(ls "$(state rd)"/snapshot-* 2>/dev/null || echo none)"

# Failures carry their reason and the exit code.
tv bl
t "debloat exits 1 when packages fail" 1 "$(rc bl debloat blocked)"
t "... and says why" "protected by the system" \
  "$(run bl debloat blocked 2>&1 >/dev/null | sed -n 's/.*FAILED *[^:]*: //p' | sort -u)"

# Originals are recorded before the write, and survive spaces.
tv ahead; echo location_mode > "$T/tv-ahead/put_then_drop"
run ahead tune >/dev/null 2>&1 || true
rm "$T/tv-ahead/put_then_drop"; run ahead tune >/dev/null 2>&1
t "a write that lands as the connection drops keeps the real original" "'3'" \
  "$(awk '$2 == "location_mode" {print $4}' "$(state ahead)/settings.txt")"
copy sp; printf 'global\tdevice_name\tTV\n' >> "$T/sp/devices/firetv-stick-4k-max-2023/settings.conf"
tv sp; echo "Living Room TV" > "$T/tv-sp/settings/global/device_name"
TWEAK_SH=$T/sp/tweak.sh run sp tune >/dev/null 2>&1; TWEAK_SH=$T/sp/tweak.sh run sp tune >/dev/null 2>&1
TWEAK_SH=$T/sp/tweak.sh run sp restore >/dev/null 2>&1
t "an original with spaces comes back whole" "Living Room TV" "$(setting sp global device_name)"
tv bs; printf '%s\n' 'Den\cTV' > "$T/tv-bs/settings/global/device_name"
TWEAK_SH=$T/sp/tweak.sh run bs tune >/dev/null 2>&1; TWEAK_SH=$T/sp/tweak.sh run bs restore >/dev/null 2>&1
t "... and one with a backslash, which echo in dash and macOS's sh would cut short" 'Den\cTV' "$(setting bs global device_name)"
tv ml; printf 'two\nlines\n' > "$T/tv-ml/settings/global/window_animation_scale"
t "a value that spans lines is left alone" "1 two" \
  "$(rc ml tune) $(head -1 "$T/tv-ml/settings/global/window_animation_scale")"

# A TV that stops answering does not hang the run.
if command -v timeout >/dev/null 2>&1 || command -v gtimeout >/dev/null 2>&1 || command -v perl >/dev/null 2>&1; then
    tv hang; echo 'disable-user --user 0 com.amazon.tv.acr' > "$T/tv-hang/hang_on"
    t "a command that never answers times out" "1 no answer within 2s" \
      "$(TWEAK_TIMEOUT=2 rc hang debloat ads) $(TWEAK_TIMEOUT=2 run hang debloat ads 2>&1 >/dev/null | sed -n 's/.*acr: //p')"
    t "... and is recorded, since it may land all the same" "yes" \
      "$(grep -qx com.amazon.tv.acr "$(state hang)/applied.txt" && echo yes || echo no)"
fi

# The undo record lives outside the clone, one per TV.
copy home; mkdir -p "$T/home"; tv home
case $(uname -s) in
    Darwin) where="$T/home/Library/Application Support/tv-tweak" ;;
    *) where="$T/home/.local/state/tv-tweak" ;;
esac
FAKE_TV=$T/tv-home FAKE_DEV=$T/dev ADB=$T/bin/adb DEVICE=127.0.0.1:5555 HOME=$T/home XDG_STATE_HOME='' \
    sh "$T/home/tweak.sh" debloat >/dev/null 2>&1
t "state lives outside the clone by default" "yes no" \
  "$([ -s "$where/firetv-stick-4k-max-2023/FAKESERIAL0001/applied.txt" ] && echo yes || echo no) $([ -e "$T/home/backups" ] && echo yes || echo no)"

tv base; run base backup >/dev/null; b=$(cat "$(state base)/baseline.txt")
run base debloat >/dev/null 2>&1; run base backup >/dev/null
t "the baseline survives a backup taken after debloat" "$b" "$(cat "$(state base)/baseline.txt")"
t "every run that changes something is logged" "yes" \
  "$(grep -q 'debloat: exit 0' "$(state base)/log.txt" && grep -q 'backup — tweak' "$(state base)/log.txt" && echo yes || echo no)"

# State written by an older version, in backups/<profile>/ inside the clone, moves to its TV's place.
copy legacy; L=$T/legacy/backups/firetv-stick-hd; mkdir -p "$L"
echo FAKESERIAL0001 > "$L/serial.txt"
printf '# disabled at backup time\ncom.amazon.dummy.music\ncom.example.userdisabled\n' > "$L/state-20260801-120000.txt"
printf '# disabled at backup time\ncom.amazon.tv.acr\n' > "$L/state-20260901-120000.txt"
ln -s state-20260901-120000.txt "$L/latest.txt"
printf 'com.amazon.tv.acr\ncom.amazon.aca\n' > "$L/applied.txt"
printf 'secure location_mode 0 3\nglobal window_animation_scale 0.0 1.0\n' > "$L/settings.txt"
tv legacy; printf 'com.amazon.tv.acr\ncom.amazon.aca\n' >> "$T/tv-legacy/disabled"
echo 0 > "$T/tv-legacy/settings/secure/location_mode"; echo 0.0 > "$T/tv-legacy/settings/global/window_animation_scale"
TWEAK_SH=$T/legacy/tweak.sh run legacy verify >/dev/null 2>&1 || true
t "older state moves out of the clone" "gone" "$([ -e "$T/legacy/backups" ] && echo still-there || echo gone)"
t "... keeping the restore list and settings" "yes yes" \
  "$([ -s "$(state legacy)/applied.txt" ] && echo yes) $([ -s "$(state legacy)/settings.txt" ] && echo yes)"
t "... with the oldest snapshot as the baseline" "com.amazon.dummy.music com.example.userdisabled" \
  "$(grep -v '^#' "$(state legacy)/baseline.txt" | tr '\n' ' ' | sed 's/ $//')"
t "... and the build the TV has now, which that layout never recorded" "Amazon/karat/karat:11/PS8180/0000:user/amz-p,release-keys" \
  "$(cat "$(state legacy)/build.txt" 2>/dev/null || true)"
t "... and restore undoes it" "0 3 1.0" \
  "$(TWEAK_SH=$T/legacy/tweak.sh rc legacy restore) $(setting legacy secure location_mode) $(setting legacy global window_animation_scale)"
copy legacy2; mkdir -p "$T/legacy2/backups/firetv-stick-hd"; echo OTHERSERIAL > "$T/legacy2/backups/firetv-stick-hd/serial.txt"
tv legacy2; TWEAK_SH=$T/legacy2/tweak.sh run legacy2 verify >/dev/null 2>&1 || true
t "older state from another TV stays where it is" "yes" "$([ -e "$T/legacy2/backups/firetv-stick-hd/serial.txt" ] && echo yes)"
# 0.1.0 moved such state without a build, so the firmware warning could never fire for that TV. A
# baseline without one gets the build of the first run that sees it, a dry run aside.
tv nb; run nb backup >/dev/null; rm "$(state nb)/build.txt"
run nb tune --dry-run >/dev/null 2>&1 || true
t "a dry run leaves a baseline without a build as it found it" "none" "$(ls "$(state nb)/build.txt" 2>/dev/null || echo none)"
run nb verify >/dev/null 2>&1 || true
sed 's/PS8180/PS8190/' "$T/tv-nb/props" > "$T/props.tmp" && mv "$T/props.tmp" "$T/tv-nb/props"
t "... and the next run notes the build, so the firmware update after it is noticed" "yes" \
  "$(run nb verify 2>/dev/null | grep -q 'WARN the firmware changed' && echo yes || echo no)"
tv ro; run ro backup >/dev/null; rm "$(state ro)/build.txt"; chmod a-w "$(state ro)"
t "... while a state directory that cannot be written does not stop verify" 0 "$(rc ro verify)"
chmod u+w "$(state ro)"

# A second TV of the same model gets its own record, and only when asked.
tv a; tv b; sed 's/FAKESERIAL0001/FAKESERIAL0002/' "$T/tv-b/props" > "$T/props.tmp" && mv "$T/props.tmp" "$T/tv-b/props"
echo com.amazon.tahoe >> "$T/tv-b/disabled"; echo 1 > "$T/tv-b/settings/secure/location_mode"
both() { s=$1; shift; FAKE_TV=$T/tv-$s FAKE_DEV=$T/dev ADB=$T/bin/adb DEVICE=127.0.0.1:5555 TWEAK_STATE=$T/state-ab sh "$ROOT/tweak.sh" "$@"; }
both a debloat >/dev/null 2>&1; both a tune >/dev/null 2>&1
t "a second TV of the same model is refused" 1 "$(if both b debloat >/dev/null 2>&1; then echo 0; else echo $?; fi)"
both b debloat --new-device >/dev/null 2>&1; both b tune >/dev/null 2>&1; both b restore >/dev/null 2>&1
t "... and with --new-device keeps its own record" "disabled 1" \
  "$(grep -qx com.amazon.tahoe "$T/tv-b/disabled" && echo disabled || echo enabled) $(setting b secure location_mode)"
t "... while the first TV can still be restored" "0 3" \
  "$(if both a restore >/dev/null 2>&1; then echo 0; else echo $?; fi) $(setting a secure location_mode)"

# The Sharp profile end to end: a model name with spaces, its own launcher and keep list.
tv sharp sharp-4k-googletv
cat > "$T/tv-sharp/props" <<PROPS
ro.product.model=SHARP 4K UHDTV
ro.product.device=maniatika
ro.serialno=FAKESHARP01
ro.build.version.release=14
ro.build.fingerprint=SHARP/maniatika/maniatika:14/UTT1.0/0000:user/release-keys
ro.build.version.security_patch=2025-09-05
init.svc.drm=running
init.svc.mediadrm=running
PROPS
echo com.google.android.apps.tv.launcherx/.home.HomeActivity > "$T/tv-sharp/stock_home"
cp "$T/tv-sharp/stock_home" "$T/tv-sharp/home_candidates"
: > "$T/tv-sharp/protected"; before=$(disabled sharp)
t "sharp: the profile is found by its model name" 0 "$(rc sharp verify)"
t "sharp: debloat and tune" "0 0" "$(rc sharp debloat) $(rc sharp tune)"
t "sharp: Prime Video goes with promo, Netflix stays" "disabled enabled" \
  "$(grep -qx com.amazon.amazonvideo.livingroom "$T/tv-sharp/disabled" && echo disabled) $(grep -qx com.netflix.ninja "$T/tv-sharp/disabled" && echo disabled || echo enabled)"
t "sharp: verify passes afterwards" 0 "$(rc sharp verify)"
t "sharp: dns takes a hostname without --force, its profile not saying the clock needs DNS" "0 hostname" \
  "$(rc sharp dns dns.example.com) $(setting sharp global private_dns_mode)"
t "sharp: restore brings it all back" "0 $before" "$(rc sharp restore) $(disabled sharp)"

# show reads plainly.
tv show
t "sleep show says when a timer is not set" "yes" \
  "$(run show sleep show | grep -q '^  screen_off_timeout  *not set' && echo yes || echo no)"
t "dns show says when the mode is Android's default" "yes" \
  "$(run show dns show | grep -q "^  mode  *not set (Android's default" && echo yes || echo no)"

# After a power cut a Fire TV's clock starts at its firmware's build date. With Private DNS on a
# hostname it can then validate neither the resolver's certificate nor look up the time that would fix
# the clock (a stick on Fire OS 8.1.8.2, 2026-11-29). dns unlock gets it out; verify says when it is in.
tv lock; run lock dns dns.example.com --force >/dev/null 2>&1; echo 9180000 > "$T/tv-lock/clock_behind"
t "verify fails on a TV whose clock locks it out, and names dns unlock" "1 yes" \
  "$(rc lock verify) $(run lock verify 2>/dev/null | grep -q 'FAIL the clock is 106 days behind, so Private DNS cannot validate — re-run: .*dns unlock$' && echo yes || echo no)"
t "dns show reports the clock and the broken resolver" "yes yes" \
  "$(run lock dns show | grep -q '^  clock  *106 days behind' && echo yes || echo no) $(run lock dns show | grep -q '^  Private DNS is broken$' && echo yes || echo no)"
t "dns unlock --dry-run says what it would do, and changes nothing" "0 yes hostname 9180000" \
  "$(rc lock dns unlock --dry-run) $(run lock dns unlock --dry-run | grep -q 'would switch Private DNS to opportunistic' && echo yes || echo no) $(setting lock global private_dns_mode) $(cat "$T/tv-lock/clock_behind")"
t "dns unlock lets the clock come right, and ends on the hostname" "0 hostname right" \
  "$(rc lock dns unlock) $(setting lock global private_dns_mode) $([ -s "$T/tv-lock/clock_behind" ] && echo out || echo right)"
t "... verify passes again" 0 "$(rc lock verify)"
t "... and the record still holds the hostname with its original, not the opportunistic in between" "hostname null" \
  "$(awk '$2 == "private_dns_mode" {print $3, $4}' "$(state lock)/settings.txt")"
t "dns unlock on a TV whose clock is right changes nothing" "0 yes" \
  "$(rc lock dns unlock) $(run lock dns unlock | grep -q 'the clock is right: nothing to unlock' && echo yes || echo no)"
tv stuck; run stuck dns dns.example.com --force >/dev/null 2>&1; echo 9180000 > "$T/tv-stuck/clock_behind"; touch "$T/tv-stuck/clock_stuck"
t "a clock that will not come right leaves the TV on opportunistic, where it works, and says so" "1 opportunistic yes" \
  "$(TWEAK_TIMEOUT=2 rc stuck dns unlock) $(setting stuck global private_dns_mode) $(TWEAK_TIMEOUT=2 run stuck dns unlock 2>&1 | grep -q 'not a hostname' && echo yes || echo no)"
tv cold; echo 9180000 > "$T/tv-cold/clock_behind"
t "verify fails on a clock that is out without Private DNS too, and points at the network" "1 yes" \
  "$(rc cold verify) $(run cold verify 2>/dev/null | grep -q 'FAIL the clock is 106 days behind: the TV has not set it; check its network' && echo yes || echo no)"

# OTA blocking is opt-in: it stops security fixes too.
tv ota1; run ota1 debloat >/dev/null 2>&1; run ota1 tune >/dev/null 2>&1
t "the default tiers leave the OTA updater alone" "enabled null" \
  "$(grep -qx com.amazon.tv.forcedotaupdater.v2 "$T/tv-ota1/disabled" && echo disabled || echo enabled) $(setting ota1 global ota_disable_automatic_update)"
t "debloat ota stops updates, packages and setting" "0 disabled 1" \
  "$(rc ota1 debloat ota) $(grep -qx com.amazon.tv.forcedotaupdater.v2 "$T/tv-ota1/disabled" && echo disabled) $(setting ota1 global ota_disable_automatic_update)"
echo 0 > "$T/tv-ota1/settings/global/ota_disable_automatic_update"
t "verify names the tier that sets a drifted setting" "yes" \
  "$(run ota1 verify 2>/dev/null | grep -q 'debloat ota$' && echo yes || echo no)"
run ota1 restore >/dev/null 2>&1
t "restore lets updates run again" "enabled null" \
  "$(grep -qx com.amazon.tv.forcedotaupdater.v2 "$T/tv-ota1/disabled" && echo disabled || echo enabled) $(setting ota1 global ota_disable_automatic_update)"

# A profile can give an entry up, as the Sharp's did with what its firmware puts back at every boot.
# What an earlier run recorded of it is then not drift, since nothing would apply it again, and restore
# still undoes it.
copy dp; P=$T/dp/devices/firetv-stick-4k-max-2023
tv dp; TWEAK_SH=$T/dp/tweak.sh run dp debloat >/dev/null 2>&1; TWEAK_SH=$T/dp/tweak.sh run dp tune >/dev/null 2>&1
n=$(grep -c . "$(state dp)/applied.txt")
awk '$2 != "com.amazon.tv.acr"' "$P/packages.conf" > "$P/new"; mv "$P/new" "$P/packages.conf"
awk '$2 != "animator_duration_scale"' "$P/settings.conf" > "$P/new"; mv "$P/new" "$P/settings.conf"
grep -vx com.amazon.tv.acr "$T/tv-dp/disabled" > "$T/tv-dp/disabled.new"; mv "$T/tv-dp/disabled.new" "$T/tv-dp/disabled"
echo 1.0 > "$T/tv-dp/settings/global/animator_duration_scale"
out=$(TWEAK_SH=$T/dp/tweak.sh run dp verify 2>&1) && r=0 || r=$?
t "what came back is not drift once the profile no longer has it" "0 yes yes" \
  "$r $(echo "$out" | grep -q '^  --   com.amazon.tv.acr is enabled again, and the profile no longer lists it$' && echo yes || echo no) $(echo "$out" | grep -q "^  --   animator_duration_scale is '1.0', and the profile no longer sets it$" && echo yes || echo no)"
t "... and the rest is still accounted for" "yes yes" \
  "$(echo "$out" | grep -q "^  ok   the other $((n - 1)) still disabled$" && echo yes || echo no) $(echo "$out" | grep -q '^  ok   the other 3 settings hold$' && echo yes || echo no)"
p=$(grep -vx com.amazon.tv.acr "$(state dp)/applied.txt" | head -1); tier=$(awk -v p="$p" '$2 == p {print $1; exit}' "$P/packages.conf")
grep -vx "$p" "$T/tv-dp/disabled" > "$T/tv-dp/disabled.new"; mv "$T/tv-dp/disabled.new" "$T/tv-dp/disabled"
out=$(TWEAK_SH=$T/dp/tweak.sh run dp verify 2>&1) && r=0 || r=$?
t "... while a package the profile still lists fails as before, and the hint names its tier alone" "1 yes yes" \
  "$r $(echo "$out" | grep -q "^  FAIL $p was re-enabled$" && echo yes || echo no) $(echo "$out" | grep -q "^  re-run: .* debloat $tier$" && echo yes || echo no)"
t "... and restore still undoes all of it" "0 null none" \
  "$(TWEAK_SH=$T/dp/tweak.sh rc dp restore) $(setting dp global animator_duration_scale) $(ls "$(state dp)/applied.txt" "$(state dp)/settings.txt" 2>/dev/null || echo none)"

# adb-off ends the session for good.
tv off
t "adb-off --dry-run leaves ADB on" "0 null" "$(rc off adb-off --dry-run) $(setting off global adb_enabled)"
t "adb-off turns ADB off" "0 0 0" "$(rc off adb-off) $(setting off global adb_enabled) $(setting off global adb_wifi_enabled)"
t "... after which the TV no longer answers" 1 "$(rc off verify)"

# A profile changes only the device it was built for, under its current name.
tv alias
t "the old profile name still works" "0" "$(rc alias --device firetv-stick-hd verify)"
t "... and says what it is now" "yes" \
  "$(run alias --device firetv-stick-hd verify 2>&1 >/dev/null | grep -q 'now firetv-stick-4k-max-2023' && echo yes || echo no)"
tv model; before=$(disabled model)
t "another device's profile is refused for changes" 1 "$(rc model --device sharp-4k-googletv debloat)"
t "... before anything is disabled" "$before" "$(disabled model)"
t "... unless --force says it was checked" 0 "$(rc model --device sharp-4k-googletv --force tune)"
tv fw; sed 's/^ro.build.version.release=11$/ro.build.version.release=12/' "$T/tv-fw/props" > "$T/props.tmp" && mv "$T/props.tmp" "$T/tv-fw/props"
t "another Android release is a warning, not a stop" "0 yes" \
  "$(rc fw tune) $(run fw tune 2>&1 >/dev/null | grep -q 'WARN this TV runs Android 12' && echo yes || echo no)"
tv ota; run ota backup >/dev/null
sed 's/PS8180/PS8190/' "$T/tv-ota/props" > "$T/props.tmp" && mv "$T/props.tmp" "$T/tv-ota/props"
t "verify notices a firmware update since the first backup" "yes" \
  "$(run ota verify 2>/dev/null | grep -q 'WARN the firmware changed' && echo yes || echo no)"

# --dry-run shows what would change, and changes nothing on the TV or in its state.
tv dry
snap() {
    disabled dry; ls -R "$T/tv-dry/settings"
    cat "$T/tv-dry/settings"/*/* "$T/tv-dry/home" "$T/tv-dry/thirdparty" 2>/dev/null || true
}
before=$(snap); echo com.example.launcher/.Home >> "$T/tv-dry/home_candidates"; echo com.example.launcher >> "$T/tv-dry/installed"
for c in "debloat" "debloat alexa" "tune" "dns dns.example.com --force" "dns auto" "dns unlock" "sleep 30" "home com.example.launcher" "apps" "backup"; do
    # shellcheck disable=SC2086  # c is a command and its arguments
    t "$c --dry-run exits 0" 0 "$(rc dry $c --dry-run)"
done
t "... the TV is untouched" "$before" "$(snap)"
t "... and no state was written" "none" "$(ls "$T/state-dry" 2>/dev/null || echo none)"
t "debloat --dry-run lists what it would disable" "yes" \
  "$(run dry debloat --dry-run | grep -q '^  would disable com.amazon.tv.acr$' && echo yes || echo no)"
t "tune --dry-run shows each change" "yes" \
  "$(run dry tune --dry-run | grep -q 'would set window_animation_scale: 1.0 -> 0.0' && echo yes || echo no)"
run dry debloat >/dev/null 2>&1; run dry tune >/dev/null 2>&1; after=$(snap); list=$(cat "$(state dry)/applied.txt")
t "restore --dry-run lists what it would undo" "yes" \
  "$(run dry restore --dry-run | grep -q 'would re-enable com.amazon.tv.acr' && echo yes || echo no)"
t "... and leaves the TV and the record as they were" "same same" \
  "$([ "$(snap)" = "$after" ] && echo same) $([ "$(cat "$(state dry)/applied.txt")" = "$list" ] && echo same)"
t "--dry-run is refused where nothing changes" 2 "$(rc dry verify --dry-run)"

# apps installs what is missing, checks every download, and records what it added.
mkdir -p "$T/curlbin"
cat > "$T/curlbin/curl" <<'EOF'
#!/bin/sh
# Fake curl: serves "pkg:<name>" for the URLs in $FAKE_CURL_MAP, 404 for anything else.
out=; url=
while [ $# -gt 0 ]; do case $1 in -o) out=$2; shift ;; -*) ;; *) url=$1 ;; esac; shift; done
echo "$url" >> "$FAKE_CURL_MAP.log"
pkg=$(awk -v u="$url" '$1 == u {print $2}' "$FAKE_CURL_MAP")
[ -n "$pkg" ] || { echo 'curl: (22) The requested URL returned error: 404' >&2; exit 22; }
printf 'pkg:%s\n' "$pkg" > "$out"
EOF
chmod +x "$T/curlbin/curl"
sum() { if command -v sha256sum >/dev/null 2>&1; then printf 'pkg:%s\n' "$1" | sha256sum | cut -d' ' -f1; else printf 'pkg:%s\n' "$1" | shasum -a 256 | cut -d' ' -f1; fi; }
copy ap; A=$T/ap/devices/firetv-stick-4k-max-2023/apps.conf
{
    echo "com.example.a|https://example.com/a.apk|$(sum com.example.a)"
    echo "com.example.opt|https://example.com/opt.apk|$(sum com.example.opt)|optional"
    echo "com.example.bad|https://example.com/bad.apk|$(sum something.else)"
    echo "com.example.fd|https://f-droid.org/repo/fd.apk|$(sum com.example.fd)"
} > "$A"
printf '%s %s\n' https://example.com/a.apk com.example.a https://example.com/opt.apk com.example.opt \
    https://example.com/bad.apk com.example.bad https://f-droid.org/archive/fd.apk com.example.fd > "$T/curlmap"
# A subshell, so the fake curl on PATH stays with these calls on macOS too.
apps() ( FAKE_CURL_MAP=$T/curlmap PATH=$T/curlbin:$PATH TWEAK_SH=$T/ap/tweak.sh run ap "$@" )
tv ap
t "apps exits 1 when one app fails its checksum" 1 "$(if apps apps >/dev/null 2>&1; then echo 0; else echo $?; fi)"
t "... but installs the rest, F-Droid from archive/, and skips optional ones" "com.example.a com.example.fd" \
  "$(sort "$T/tv-ap/thirdparty" | tr '\n' ' ' | sed 's/ $//')"
t "... and records what it added" "com.example.a com.example.fd" "$(sort "$(state ap)/apps.txt" | tr '\n' ' ' | sed 's/ $//')"
: > "$T/curlmap.log"; apps apps >/dev/null 2>&1 || true
t "a second run downloads only what is still missing" "https://example.com/bad.apk" "$(cat "$T/curlmap.log")"
t "an optional app installs when named" "0 yes" \
  "$(if apps apps com.example.opt >/dev/null 2>&1; then echo 0; else echo $?; fi) $(grep -qx com.example.opt "$T/tv-ap/thirdparty" && echo yes)"
t "an app not in apps.conf is refused" 1 "$(if apps apps com.example.nope >/dev/null 2>&1; then echo 0; else echo $?; fi)"
apps restore >/dev/null 2>&1 || true
t "restore leaves sideloads alone without --apps" "yes" "$(grep -qx com.example.a "$T/tv-ap/thirdparty" && echo yes)"
t "restore --apps removes everything apps added" "0 none" \
  "$(if apps restore --apps >/dev/null 2>&1; then echo 0; else echo $?; fi) $(if [ -s "$T/tv-ap/thirdparty" ]; then cat "$T/tv-ap/thirdparty"; else echo none; fi)"
tv ap; apps apps >/dev/null 2>&1 || true
for f in installed thirdparty; do grep -vx com.example.fd "$T/tv-ap/$f" > "$T/tv-ap/$f.new"; mv "$T/tv-ap/$f.new" "$T/tv-ap/$f"; done
out=$(apps restore --apps 2>&1) && r=0 || r=$?
t "restore --apps passes over an app removed by hand since, says so, and finishes" "0 yes none" \
  "$r $(echo "$out" | grep -q '^  gone  *com.example.fd: no longer on the TV' && echo yes || echo no) $(ls "$(state ap)/apps.txt" 2>/dev/null || echo none)"

tv inf
t "info shows the security patch level beside the build" "yes" \
  "$(run inf info 2>/dev/null | grep -q 'ro.build.version.security_patch *2025-03-05' && echo yes)"

# apps status shows what is there; apps --upgrade puts the pins over it, a Play Store app aside.
copy up; cp "$A" "$T/up/devices/firetv-stick-4k-max-2023/apps.conf"; echo "com.example.play|play|" >> "$T/up/devices/firetv-stick-4k-max-2023/apps.conf"
appsu() ( FAKE_CURL_MAP=$T/curlmap PATH=$T/curlbin:$PATH TWEAK_SH=$T/up/tweak.sh run up "$@" )
tv up; printf 'com.example.a\ncom.example.play\n' >> "$T/tv-up/installed"; echo "com.example.a 0.9" > "$T/tv-up/versions"
st=$(appsu apps status 2>/dev/null)
t "apps status lists each app with its installed version and its pin" "yes yes yes" \
  "$(echo "$st" | grep -q 'com.example.a .*installed 0.9 .*pin a.apk' && echo yes) $(echo "$st" | grep -q 'com.example.fd .*not installed' && echo yes) $(echo "$st" | grep -q 'com.example.play .*pin Play Store' && echo yes)"
: > "$T/curlmap.log"; appsu apps com.example.a >/dev/null 2>&1
t "apps leaves an installed app alone; apps --upgrade replaces it and records it once" "yes 0 yes 1" \
  "$([ ! -s "$T/curlmap.log" ] && echo yes) $(if appsu apps --upgrade com.example.a >/dev/null 2>&1; then echo 0; else echo $?; fi) $(grep -q a.apk "$T/curlmap.log" && echo yes) $(appsu apps --upgrade com.example.a >/dev/null 2>&1; grep -cx com.example.a "$(state up)/apps.txt")"
t "--upgrade belongs to apps, apps status takes nothing else, and a Play Store app is left to the store" "2 2 yes" \
  "$(rc up verify --upgrade) $(rc up apps status extra) $(appsu apps --upgrade com.example.play 2>/dev/null | grep -q 'updates through the Play Store' && echo yes)"

# restore also puts the launcher back.
tv hm; echo com.example.launcher/.Home >> "$T/tv-hm/home_candidates"; echo com.example.launcher >> "$T/tv-hm/installed"
run hm debloat >/dev/null 2>&1; run hm home com.example.launcher >/dev/null 2>&1
t "home changes the launcher" "com.example.launcher/.Home" "$(cat "$T/tv-hm/home")"
# set-home-activity prints Success even where a higher-priority stock launcher keeps the Home button.
t "home says when Home still goes to the stock launcher" "yes" \
  "$(run hm home com.example.launcher 2>&1 | grep -q 'Home still goes to com.amazon.tv.launcher/' && echo yes || echo no)"
t "verify checks where Home goes, and names the setting it ignores" "0 yes yes" \
  "$(rc hm verify) $(run hm verify | grep -q '^  ok   com.amazon.tv.launcher/' && echo yes) $(run hm verify | grep -q 'WARN com.example.launcher is set as home' && echo yes)"
t "home show prints where Home goes, and the setting Android ignores" "yes yes" \
  "$(run hm home show 2>/dev/null | grep -qx 'com.amazon.tv.launcher/.ui.HomeActivity_vNext' && echo yes) $(run hm home show 2>&1 >/dev/null | grep -q 'com.example.launcher is set as home' && echo yes)"
echo 'com.example.launcher/com.example.launcher.Svc:com.other/.X' > "$T/tv-hm/settings/secure/enabled_accessibility_services"
t "a launcher that takes Home over with its accessibility service is the working state, not a warning" "0 yes no yes" \
  "$(rc hm verify) $(run hm verify | grep -q 'ok   com.example.launcher takes the Home button over' && echo yes) $(run hm verify | grep -q 'WARN com.example.launcher' && echo yes || echo no) $(run hm home show 2>&1 >/dev/null | grep -q 'takes the Home button over' && echo yes)"
rm -f "$T/tv-hm/settings/secure/enabled_accessibility_services"
run hm restore >/dev/null 2>&1
t "restore puts the previous launcher back" "com.amazon.tv.launcher/.ui.HomeActivity_vNext" "$(cat "$T/tv-hm/home")"
tv hq; echo "com.example.launcher/.Home;touch\${IFS}$T/tv-hq/pwned" >> "$T/tv-hq/home_candidates"; echo com.example.launcher >> "$T/tv-hq/installed"
t "home refuses a component name from the TV that holds shell syntax" "1 no" \
  "$(rc hq home com.example.launcher) $([ -e "$T/tv-hq/pwned" ] && echo yes || echo no)"
tv hf; touch "$T/tv-hf/home_follows"; echo com.example.launcher/.Home >> "$T/tv-hf/home_candidates"; echo com.example.launcher >> "$T/tv-hf/installed"
t "home has nothing to add where Android follows it" "0 no" \
  "$(rc hf home com.example.launcher) $(run hf home com.example.launcher 2>&1 | grep -q 'Home still goes' && echo yes || echo no)"
# The preference names an accepted launcher, but Home lands elsewhere, as when a setup wizard takes it.
tv hx; echo com.amazon.tv.launcher/.ui.HomeActivity_vNext > "$T/tv-hx/home"; echo com.example.setupwizard/.RecoveryActivity > "$T/tv-hx/stock_home"
t "verify fails when Home goes elsewhere than the launcher set" 1 "$(rc hx verify)"

# Started through a symlink, as from ~/bin, it still finds its profiles.
copy ln; mkdir -p "$T/lnbin"; ln -s "$T/ln/tweak.sh" "$T/lnbin/tweak"
tv ln; t "a symlink to tweak.sh still finds devices/" 0 "$(TWEAK_SH=$T/lnbin/tweak rc ln verify)"

# keep.conf protects whatever the spelling, and a profile that cannot be read safely stops the run.
copy kc; P=$T/kc/devices/firetv-stick-4k-max-2023
printf 'ads\tcom.amazon.firebat\t# a bad edit\n' >> "$P/packages.conf"
sed 's/^com\.amazon\.firebat$/com.amazon.firebat   # Prime Video/' "$P/keep.conf" > "$P/keep.new"; mv "$P/keep.new" "$P/keep.conf"
tv kc; TWEAK_SH=$T/kc/tweak.sh run kc debloat ads >/dev/null 2>&1 || true
t "a listed keep.conf entry stays enabled whatever packages.conf says" "enabled" \
  "$(grep -qx com.amazon.firebat "$T/tv-kc/disabled" && echo disabled || echo enabled)"
copy semi; printf 'ads\tcom.amazon.firebat;\n' >> "$T/semi/devices/firetv-stick-4k-max-2023/packages.conf"
tv semi; before=$(disabled semi)
t "a ';' after a package name stops debloat" 1 "$(TWEAK_SH=$T/semi/tweak.sh rc semi debloat ads)"
t "... before anything is disabled" "$before" "$(disabled semi)"

# --- homelab/tv-verify.sh: verify for a timer, the report to a webhook ------------------------------
mkdir -p "$T/hookbin"
cat > "$T/hookbin/curl" <<'EOF'
#!/bin/sh
# Fake webhook: keeps its arguments and the config it reads on stdin (-K -), and in $FAKE_HOOK the
# body from that config, unescaped as curl does.
printf '%s\n' "$*" > "$FAKE_HOOK.args"
cat > "$FAKE_HOOK.config"
sed -n 's/^data-binary = "\(.*\)"$/\1/p' "$FAKE_HOOK.config" | sed 's/\\\\/\\/g; s/\\"/"/g' > "$FAKE_HOOK"
EOF
chmod +x "$T/hookbin/curl"
# tvv <tv> <args...>: tv-verify.sh with that TV's fake adb and state; the webhook lands in $T/hook-<tv>.
tvv() ( s=$1; shift; FAKE_TV=$T/tv-$s FAKE_DEV=$T/dev ADB=$T/bin/adb TWEAK_STATE=$T/state-$s FAKE_HOOK=$T/hook-$s \
        PATH=$T/hookbin:$PATH WEBHOOK_URL=https://hook.example.invalid/x sh "$ROOT/homelab/tv-verify.sh" "$@" )
rcv() { if tvv "$@" >/dev/null 2>&1; then echo 0; else echo $?; fi; }
tv vf; run vf debloat >/dev/null 2>&1; run vf tune >/dev/null 2>&1
t "tv-verify passes a TV without drift and posts nothing" "0 no" \
  "$(rcv vf firetv-stick-4k-max-2023=127.0.0.1:5555) $([ -e "$T/hook-vf" ] && echo yes || echo no)"
p=$(head -1 "$(state vf)/applied.txt"); grep -vx "$p" "$T/tv-vf/disabled" > "$T/tv-vf/disabled.new"; mv "$T/tv-vf/disabled.new" "$T/tv-vf/disabled"
t "tv-verify fails on drift and posts the FAIL line as JSON" "1 yes yes" \
  "$(rcv vf firetv-stick-4k-max-2023=127.0.0.1:5555) $(grep -q "$p was re-enabled" "$T/hook-vf" && echo yes || echo no) $(grep -q '^{"content": "tv-verify: 1 of 1 TVs failed' "$T/hook-vf" && echo yes || echo no)"
# The URL holds the webhook's token, and every local user can read a command line.
t "tv-verify gives curl the webhook URL in a config on stdin, not on its command line" "no yes" \
  "$(grep -q 'hook\.example\.invalid' "$T/hook-vf.args" && echo yes || echo no) $(grep -qxF 'url = "https://hook.example.invalid/x"' "$T/hook-vf.config" && echo yes || echo no)"
tv vg; touch "$T/tv-vg/unplugged"
t "tv-verify counts a TV that does not answer as failed" "1 yes" \
  "$(rcv vg firetv-stick-4k-max-2023=127.0.0.1:5555) $(grep -q 'error: no shell' "$T/hook-vg" && echo yes || echo no)"
# Nobody is at the TV when a timer runs: the report has to say that it wants authorising again.
tv vu; echo 99 > "$T/tv-vu/unauthorised"
t "tv-verify reports a TV that has forgotten this computer's key in those words" "1 yes" \
  "$(TWEAK_TIMEOUT=2 rcv vu firetv-stick-4k-max-2023=127.0.0.1:5555) $(grep -q 'has not authorised this computer' "$T/hook-vu" && echo yes || echo no)"
t "tv-verify refuses a target without a profile, a bad profile name and a plain-http webhook before connecting" "2 2 2" \
  "$(rcv vf 127.0.0.1:5555) $(rcv vf 'bad profile=127.0.0.1:5555') $(rcv vf --webhook http://hook.example.invalid/x firetv-stick-4k-max-2023=127.0.0.1:5555)"
t "tv-verify refuses a webhook URL of two lines, which would add a line to curl's config" 2 \
  "$(rcv vf --webhook "$(printf 'https://hook.example.invalid/x\noutput = /dev/null')" firetv-stick-4k-max-2023=127.0.0.1:5555)"
# A report too long for one message is cut between lines: here a cut at a byte count lands inside a dash.
cat > "$T/longverify" <<'EOF'
#!/bin/sh
i=0; while [ "$i" -lt 100 ]; do echo '  FAIL ————————————————————'; i=$((i + 1)); done; exit 1
EOF
( TWEAK_SH=$T/longverify FAKE_HOOK=$T/hook-long PATH=$T/hookbin:$PATH WEBHOOK_URL=https://hook.example.invalid/x \
    sh "$ROOT/homelab/tv-verify.sh" v=127.0.0.1:5555 ) >/dev/null 2>&1 || true
# Every FAIL line that reached the webhook is whole; comparing bytes needs no iconv, which differs
# between macOS and GNU.
fail_line='  FAIL ————————————————————'
posted=$(LC_ALL=C awk '{ gsub(/\\n/, "\n"); print }' "$T/hook-long" 2>/dev/null | LC_ALL=C sed 's/"}$//' \
    | LC_ALL=C grep -a '^  FAIL ' || true)
t "tv-verify cuts a long report between lines, so the webhook gets valid UTF-8" "yes 0" \
  "$([ -n "$posted" ] && echo yes || echo no) $(printf '%s\n' "$posted" | LC_ALL=C grep -acvxF -- "$fail_line" || true)"
cat > "$T/quoteverify" <<'EOF'
#!/bin/sh
printf '%s\n' '  FAIL a "quoted" value with a \ backslash'; exit 1
EOF
( TWEAK_SH=$T/quoteverify FAKE_HOOK=$T/hook-quote PATH=$T/hookbin:$PATH WEBHOOK_URL=https://hook.example.invalid/x \
    sh "$ROOT/homelab/tv-verify.sh" v=127.0.0.1:5555 ) >/dev/null 2>&1 || true
t "tv-verify escapes quotes and backslashes for JSON, and again for curl's config" \
  '{"content": "tv-verify: 1 of 1 TVs failed\nFAIL  v 127.0.0.1:5555\n  FAIL a \"quoted\" value with a \\ backslash"}' \
  "$(cat "$T/hook-quote" 2>/dev/null)"

[ "$fail" -eq 0 ] && echo "all passed" || echo "FAILURES"
exit "$fail"
