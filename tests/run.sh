#!/usr/bin/env bash
# Runs the updater against a throwaway Arch root with its own repo, real pacman and real
# compiled libraries. Needs Arch, gcc, fakeroot, bsdtar, expac. Touches nothing outside a temp folder.
# Usage: tests/run.sh [scenario ...]    SCRIPT=path to test another version
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); SCRIPT=${SCRIPT:-$HERE/../arch-sdcard-updater.sh}
SRC=$(mktemp -d); trap 'rm -rf "$SRC"' EXIT

# lib NAME SOVERSION, bin NAME LIB SOVERSION: tiny real ELF files in $SRC/$OUT
lib() { mkdir -p "$SRC/$1-$2/usr/lib"; echo "int $1_f(void){return $2;}" | gcc -shared -fPIC -x c - -Wl,-soname,"lib$1.so.$2" -o "$SRC/$1-$2/usr/lib/lib$1.so.$2"; }
bin() { mkdir -p "$SRC/$1-$3/usr/bin"; echo "int $2_f(void);int main(void){return $2_f()*0;}" | gcc -x c - -x none "$SRC/$2-$3/usr/lib/lib$2.so.$3" -o "$SRC/$1-$3/usr/bin/$1"; }
plug() { mkdir -p "$SRC/$1-$3/usr/lib"; echo "int $2_f(void);int $1_f(void){return $2_f();}" | gcc -shared -fPIC -x c - -x none "$SRC/$2-$3/usr/lib/lib$2.so.$3" -Wl,-soname,"lib$1.so.1" -o "$SRC/$1-$3/usr/lib/lib$1.so.1"; }
lib crypt 3; lib crypt 4
for v in 3 4; do plug dirlib crypt $v; bin boottool crypt $v; bin rescue crypt $v; bin homemade crypt $v; mkdir -p "$SRC/plain-$v/usr/bin"; cp "$(type -P true)" "$SRC/plain-$v/usr/bin/plain"; done

# pkg NAME VERSION CONTENT [depend...]: a package file in $T/repo or $T/old
pkg() {
    local n=$1 v=$2 from=$3 d; shift 3; d=$(mktemp -d "$T/b.XXX"); cp -a "$SRC/$from/." "$d/"
    mkdir -p "$d/usr/share/$n"; head -c "${PAD:-200000}" /dev/urandom > "$d/usr/share/$n/data"
    { echo "pkgname = $n"; echo "pkgbase = $n"; echo "pkgver = $v-1"; echo "pkgdesc = test"; echo "url = x"; echo "builddate = 1"; echo "packager = t"
      echo "size = $(du -sb "$d" | cut -f1)"; echo "arch = x86_64"; for x in "$@"; do echo "depend = $x"; done; } > "$d/.PKGINFO"
    (cd "$d" && bsdtar -cf - .PKGINFO usr | zstd -q > "$T/$OUT/$n-$v-1-x86_64.pkg.tar.zst"); rm -rf "$d"
}

setup() {
    T=$(mktemp -d); mkdir -p "$T"/{root/var/lib/pacman,cache,repo,old,hooks,bin,home}
    for h in /usr/share/libalpm/hooks/*.hook; do ln -s /dev/null "$T/hooks/$(basename "$h")"; done
    OUT=old;  pkg crypt 3 crypt-3; pkg dirlib 1 dirlib-3 crypt; pkg boottool 1 boottool-3 crypt; pkg rescue 1 rescue-3 crypt=3 dirlib; PAD=${PLAIN_PAD:-${PAD:-200000}} pkg plain 1 plain-3; pkg homemade 1 homemade-3 crypt
    OUT=repo; pkg crypt 4 crypt-4; pkg dirlib 2 dirlib-4 crypt; pkg boottool 2 boottool-4 crypt; pkg rescue 2 rescue-4 crypt=4 dirlib; PAD=${PLAIN_PAD:-${PAD:-200000}} pkg plain 2 plain-4
    repo-add -q "$T/repo/t.db.tar.gz" "$T"/repo/*.zst >/dev/null 2>&1
    cat > "$T/pacman.conf" <<X
[options]
RootDir = $T/root
DBPath = $T/root/var/lib/pacman
CacheDir = $T/cache
LogFile = $T/pacman.log
HookDir = $T/hooks
Architecture = x86_64
SigLevel = Never
DisableSandbox
[t]
Server = file://$T/repo
X
    # The updater's commands, pointed at the throwaway root. After every pacman run as root, look for broken programs.
    printf '#!/bin/sh\nexec /usr/bin/pacman --config %s/pacman.conf "$@"\n' "$T" > "$T/bin/pacman"
    printf '#!/bin/sh\nexec /usr/bin/expac --config %s/pacman.conf "$@"\n' "$T" > "$T/bin/expac"
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/yay"; cp "$T/bin/yay" "$T/bin/curl"
    printf '#!/bin/sh\ncase "$*" in *avail*-m*) echo Avail; echo $((%s - %s * $(du -sm %s | cut -f1)));; *) exec /usr/bin/df "$@";; esac\n' "$FREE_MB" "${SPENDS:-0}" "$T/cache" > "$T/bin/df"   # SPENDS=1: downloads use it up
    cat > "$T/bin/sudo" <<X
#!/bin/bash
[ "\$1" = -V ] && exit 0
fakeroot -- "\$@"; rc=\$?
case "\$*" in *pacman*) $T/bin/broken "after: \$*" >> $T/broken;; esac
[ -e $T/bootfail ] && case "\$*" in *"pacman -S "*|*"pacman -Su"*) echo "==> WARNING: errors were encountered during the build. The image may not be complete.";; esac
exit \$rc
X
    cat > "$T/bin/broken" <<X
#!/bin/bash
for f in $T/root/usr/bin/* $T/root/usr/lib/*.so.*; do
    [ "\${f##*/}" = homemade ] && continue
    for n in \$(readelf -d "\$f" | sed -n 's/.*NEEDED.*\[\(lib\(crypt\|dirlib\)[^]]*\)\]/\1/p'); do [ -e "$T/root/usr/lib/\$n" ] || echo "\${f##*/} lacks \$n \$1"; done
done
X
    chmod +x "$T"/bin/*; : > "$T/broken"
    fakeroot /usr/bin/pacman --config "$T/pacman.conf" -U --noconfirm "$T"/old/*.zst > "$T/setup.log" 2>&1 || { cat "$T/setup.log"; exit 1; }
}

run() { env -u TMUX -u SSH_CONNECTION HOME="$T/home" XDG_CONFIG_HOME= XDG_CACHE_HOME= PATH="$T/bin:$PATH" LD_LIBRARY_PATH="$T/root/usr/lib" \
        SDUPDATE_VITAL="$T/root/usr/bin/rescue $T/root/usr/bin/boottool" timeout 100 bash "$SCRIPT" > "$T/out" 2>&1; RC=$?; }
version() { "$T/bin/pacman" -Q "$1" | cut -d' ' -f2; }
BAD=0
check() { if eval "$2"; then echo "  ok    $1"; else echo "  FAIL  $1"; BAD=1; fi; }
finish() { check "no program lost a library at any point" '[ ! -s "$T/broken" ]'; [ $BAD = 0 ] || { sort -u "$T/broken" | head; tail -45 "$T/out"; }; rm -rf "$T"; return $BAD; }

room() { FREE_MB=5000 setup; run
    check "exit 0" '[ $RC = 0 ]'
    check "one full upgrade" '[ "$(grep -c "transaction started" "$T/pacman.log")" = 2 ]'
    check "everything new" '[ "$(version crypt) $(version boottool) $(version plain)" = "4-1 2-1 2-1" ]'; finish; }
steps() { PAD=600000 PLAIN_PAD=3300000 FREE_MB=204 setup; run
    check "exit 0" '[ $RC = 0 ]'
    check "not a full upgrade" 'grep -q "small steps" "$T/out"'
    check "undeclared library users came along" 'grep -q "shared libraries" "$T/out"'
    check "everything new" '[ "$(version crypt) $(version boottool) $(version dirlib) $(version rescue) $(version plain)" = "4-1 2-1 2-1 2-1 2-1" ]'
    check "package without an update is named" 'grep -q "homemade needs libcrypt.so.3" "$T/out"'; finish; }
tight() { SPENDS=1 PAD=1500000 FREE_MB=204 setup; run
    check "exit 0" '[ $RC = 0 ]'
    check "the unrelated package is updated" '[ "$(version plain)" = 2-1 ]'
    check "the library group is held whole" '[ "$(version crypt) $(version boottool) $(version dirlib) $(version rescue)" = "3-1 1-1 1-1 1-1" ]'
    check "says how much space it needs" 'grep -q "more free space" "$T/out"'
    check "its downloads are removed" '! ls "$T/cache" | grep -qE "^(crypt|boottool|dirlib|rescue)-"'; finish; }
bootfail() { FREE_MB=5000 setup; touch "$T/bootfail"; run
    check "stops with an error" '[ $RC = 1 ]'
    check "says not to reboot" 'grep -q "DO NOT REBOOT" "$T/out"'
    check "not logged as a success" '! ls "$T"/home/.cache/arch-sdcard-updater/success-* 2>/dev/null'; finish; }
ignored() { FREE_MB=5000 setup; sed -i 's/^SigLevel/IgnorePkg = plain\nSigLevel/' "$T/pacman.conf"; run
    check "exit 0" '[ $RC = 0 ]'
    check "IgnorePkg is respected" '[ "$(version plain) $(version crypt)" = "1-1 4-1" ]'; finish; }

rc=0; for s in "${@:-room steps tight bootfail ignored}"; do for t in $s; do ( BAD=0; o=$($t); r=$?; echo "$t"; echo "$o"; exit $r ) & done; done
for j in $(jobs -p); do wait "$j" || rc=1; done; [ $rc = 0 ] && echo "ALL PASSED"; exit $rc
