#!/bin/sh
# Tests emperor in a temporary directory. Needs root, nothing outside changes.
set -u
top=$(cd "$(dirname "$0")/.." && pwd)
dir=$(mktemp -d) || exit 1
trap 'rm -rf "$dir"' EXIT
root=$dir/root
repo=$dir/repo
passed=0
failed=0
export SOURCES="$dir/sources" WORK="$dir/work" JOBS=1

e() { sh "$top/emperor/emperor" --root "$root" -y "$@" > "$dir/out" 2>&1 < /dev/null; }

result() {
	if [ "$1" = 0 ]; then passed=$((passed + 1)); echo "ok      $2"
	else failed=$((failed + 1)); echo "FAILED  $2"; sed 's/^/        /' "$dir/out"; fi
}
ok() { text=$1; shift; "$@"; result $? "$text"; }
no() { text=$1; shift; if "$@"; then result 1 "$text"; else result 0 "$text"; fi; }
says() { grep -q -- "$1" "$dir/out"; }

# recipe NAME VERSION DEPENDS, the build script comes from standard input
recipe() {
	mkdir -p "$dir/recipes/$1"
	echo "$2" > "$dir/recipes/$1/version"
	echo 1 > "$dir/recipes/$1/release"
	echo "Test package $1" > "$dir/recipes/$1/about"
	printf '%s\n' $3 > "$dir/recipes/$1/depends"
	cat > "$dir/recipes/$1/build"
}
build() { sh "$top/emperor/emperor-build" "$dir/recipes/$1" "$repo" > "$dir/out" 2>&1; }
index() { sh "$top/emperor/emperor-index" "$repo" "${1:-rolling}" "$(uname -m)" "${2:-$dir/key}" > "$dir/out" 2>&1; }

mkdir -p "$repo" "$root/etc/emperor/keys"
openssl genpkey -algorithm ed25519 -out "$dir/key" 2>/dev/null
openssl genpkey -algorithm ed25519 -out "$dir/other" 2>/dev/null
openssl pkey -in "$dir/key" -pubout -out "$root/etc/emperor/keys/test.pem"
printf 'channel=rolling\nserver=file://%s\n' "$repo" > "$root/etc/emperor/emperor.conf"

recipe base 1.0 "" <<'EOF'
mkdir -p "$1/usr/bin" "$1/etc"
echo base > "$1/usr/bin/base"
EOF
touch "$dir/recipes/base/essential"
recipe lib 1.0 base <<'EOF'
mkdir -p "$1/usr/lib/lib"
echo one > "$1/usr/lib/lib/data"
echo old > "$1/usr/lib/lib/old file"
ln -s data "$1/usr/lib/lib/link"
EOF
recipe app 1.0 lib <<'EOF'
mkdir -p "$1/usr/bin" "$1/etc/app" "$1/usr/share/app/private"
echo app > "$1/usr/bin/app"
chmod 4755 "$1/usr/bin/app"
chmod 700 "$1/usr/share/app/private"
echo 1 > "$1/etc/app/a.conf"
echo 1 > "$1/etc/app/b.conf"
ln -s one "$1/etc/app/link"
EOF
recipe clash 1.0 "" <<'EOF'
mkdir -p "$1/usr/bin"
echo clash > "$1/usr/bin/app"
EOF
recipe broken 1.0 missing <<'EOF'
mkdir -p "$1/usr/bin"
echo broken > "$1/usr/bin/broken"
EOF
recipe wrong 1.0 "" <<'EOF'
mkdir -p "$1/lib"
echo wrong > "$1/lib/wrong"
EOF

ok "list on an empty system" e list
ok "history on an empty system" e history
ok "and it says so" says "Nothing is recorded"
for p in base lib app clash broken; do ok "build $p" build $p; done
no "build refuses files in /lib" build wrong
first=$(sha256sum "$repo"/app-*.zst)
ok "build app again" build app
ok "building twice gives the same package" [ "$first" = "$(sha256sum "$repo"/app-*.zst)" ]
ok "write the index" index
if sh "$top/emperor/emperor-index" "$repo" rolling other "$dir/key" > "$dir/out" 2>&1; then r=1; else r=0; fi
result $r "an empty index is refused"

recipe names-inside 1.0 "" <<'EOF'
mkdir -p "$1/usr/share/inside"
echo "$name $version ${options%% *} $JOBS" > "$1/usr/share/inside/recipe"
sh -c 'echo "${SOURCES-}${WORK-}${JOBS-}${name-}${version-}${recipe-}${options-}."' > "$1/usr/share/inside/programs"
[ -d "$SOURCES" ] && [ -f "$recipe/build" ] && [ $# = 1 ]
EOF
ok "build a package that looks at its variables" build names-inside
inside() { zstd -dcq "$repo"/names-inside-*.zst | tar -xOf - "./usr/share/inside/$1"; }
ok "the recipe knows its names" [ "$(inside recipe)" = "names-inside 1.0 --prefix=/usr 1" ]
ok "the programs it starts do not" [ "$(inside programs)" = . ]
printf 'false\ntrue\n' > "$dir/recipes/names-inside/build"
no "a command that fails ends the build" build names-inside
rm -rf "$dir/recipes/names-inside" "$repo"/names-inside-*

recipe fetched 1.0 "" <<'EOF'
mkdir -p "$1/usr/share/fetched"
cp "$SOURCES/data" "$1/usr/share/fetched/"
EOF
mkdir "$dir/bin"
cat > "$dir/bin/curl" <<'EOF'
#!/bin/sh
while [ "$1" != -o ]; do shift; done
case $3 in https://mirror.example/*) echo "$3" >> "$ASKED"; [ -f "${MIRRORED:-}" ] || exit 22; CONTENT=$MIRRORED ;; esac
cat "$CONTENT" > "$2"
EOF
chmod 755 "$dir/bin/curl"
echo good > "$dir/good-data"; echo bad > "$dir/bad-data"
echo https://example.org/data > "$dir/recipes/fetched/sources"
sha256sum < "$dir/good-data" | cut -d ' ' -f 1 > "$dir/recipes/fetched/checksums"
fetched() { PATH="$dir/bin:$PATH" CONTENT="$dir/$1" ASKED="$dir/asked" build fetched; }
no "a wrong download is refused" fetched bad-data
ok "and not kept" [ ! -e "$SOURCES/data" ]
export MIRROR=https://mirror.example/sources
no "a mirror without the file does not help" fetched bad-data
MIRRORED=$dir/bad-data; export MIRRORED
no "a wrong copy is refused too" fetched bad-data
ok "and not kept" [ ! -e "$SOURCES/data" ]
MIRRORED=$dir/good-data
ok "a changed source comes from the mirror" fetched bad-data
ok "its name begins with the checksum" grep -qx "$MIRROR/$(cut -c 1-12 "$dir/recipes/fetched/checksums")-data" "$dir/asked"
unset MIRROR MIRRORED; rm "$SOURCES/data"
ok "the next try gets the right one" fetched good-data
rm -rf "$dir/recipes/fetched" "$repo"/fetched-*

recipe licensed 1.0 "" <<'EOF'
install -D -m 644 NOTES "$1/usr/share/licensed/NOTES"
EOF
mkdir -p "$dir/licensed/licensed-1.0/LICENSES" "$dir/licensed/licensed-1.0/doc"
for f in COPYING LICENSE.txt NOTES LICENSES/MIT.txt doc/terms; do echo "$f" > "$dir/licensed/licensed-1.0/$f"; done
tar -czf "$SOURCES/licensed-1.0.tar.gz" -C "$dir/licensed" licensed-1.0
echo doc/terms > "$dir/recipes/licensed/licenses"
echo https://example.org/licensed-1.0.tar.gz > "$dir/recipes/licensed/sources"
sha256sum < "$SOURCES/licensed-1.0.tar.gz" | cut -d ' ' -f 1 > "$dir/recipes/licensed/checksums"
ok "build a package from an archive" build licensed
ok "it contains the licence texts" [ "$(zstd -dcq "$repo"/licensed-*.zst | tar -t | sed -n 's|^./usr/share/licenses/licensed/||p' | tr '\n' ' ')" = " COPYING LICENSE.txt MIT.txt terms " ]
rm -rf "$dir/recipes/licensed" "$repo"/licensed-*
recipe plain 1.0 "" <<'EOF'
install -d "$1/usr/share/plain"
EOF
echo ours > "$dir/LICENSE"
ok "build a package without a source" build plain
ok "it has the licence of the recipes" [ "$(zstd -dcq "$repo"/plain-*.zst | tar -xOf - ./usr/share/licenses/plain/LICENSE)" = ours ]
rm -rf "$dir/LICENSE" "$dir/recipes/plain" "$repo"/plain-*

no "upgrade before update" e upgrade
ok "update" e update
index rolling "$dir/other"
no "index with an unknown key is refused" e update
index stable
no "index of another channel is refused" e update
index
cp "$repo/index" "$dir/index.old"; cp "$repo/index.sig" "$dir/index.old.sig"
sleep 1; index; e update
cp "$dir/index.old" "$repo/index"; cp "$dir/index.old.sig" "$repo/index.sig"
no "older index is refused" e update
echo "x" >> "$repo/index"
no "changed index is refused" e update
sleep 1; index
sed 's/Test package app/Test package App/' "$repo/index" > "$dir/index.changed"
cp "$dir/index.changed" "$repo/index"
no "a well-formed index with the signature of another one is refused" e update
ok "because of the signature" says "signature of the package index is not valid"
# A server that still has the signature of the index before for COUNT requests
mkdir "$dir/mixed"
cat > "$dir/mixed/curl" <<'EOF'
#!/bin/sh
for last; do :; done
while [ "$1" != -o ]; do shift; done
file=${last#http://mixed.example/}
if [ "$file" = index ] && [ "$(cat "$MIXED/away" 2>/dev/null || echo 0)" -gt 0 ]; then
	echo $(($(cat "$MIXED/away") - 1)) > "$MIXED/away"
	exit "${CODE:-22}"
fi
if [ "$file" = index.sig ] && [ "$(cat "$MIXED/count")" -gt 0 ]; then
	echo $(($(cat "$MIXED/count") - 1)) > "$MIXED/count"
	file=index.old.sig
	[ -z "${GONE:-}" ] || exit 22
fi
cp "$MIXED/$file" "$2"
EOF
chmod 755 "$dir/mixed/curl"
sleep 1; index
cp "$repo/index" "$repo/index.sig" "$dir/index.old.sig" "$dir/mixed/"
cp "$root/etc/emperor/emperor.conf" "$dir/emperor.conf"
printf 'channel=rolling\nserver=http://mixed.example\n' > "$root/etc/emperor/emperor.conf"
mixed() { echo "$1" > "$dir/mixed/count"; PATH=$dir/mixed:$PATH MIXED=$dir/mixed EMPEROR_WAIT=0 e update; }
ok "a server that is being updated gets another try" mixed 2
ok "and says why" says "do not belong together"
export GONE=yes
ok "also when the signature is missing for a moment" mixed 2
unset GONE
no "a signature that stays wrong is refused" mixed 9
ok "with the reason" says "signature of the package index is not valid"
echo 1 > "$dir/mixed/away"
ok "an index that is missing for a moment gets another try" mixed 0
ok "and says why" says "has no index"
echo 9 > "$dir/mixed/away"
no "an index that stays missing is an error" mixed 0
ok "with the reason" says "cannot fetch the package index"
ok "after two tries" [ "$(cat "$dir/mixed/away")" = 7 ]
echo 9 > "$dir/mixed/away"; export CODE=6
no "without a network there is no second try" mixed 0
ok "it ends at once" [ "$(cat "$dir/mixed/away")" = 8 ]
unset CODE; rm "$dir/mixed/away"
mv "$dir/emperor.conf" "$root/etc/emperor/emperor.conf"
recipe whole 2.0 half <<'EOF'
mkdir -p "$1/usr/bin" "$1/usr/lib"
echo whole > "$1/usr/bin/whole"
echo half > "$1/usr/lib/libhalf.so.1"
echo odd > "$1/usr/lib/odd\\x2dname"
install -d -m 750 "$1/usr/lib/half"
echo data > "$1/usr/lib/half/data"
EOF
mkdir "$dir/recipes/half"
echo whole > "$dir/recipes/half/part-of"
echo "Part of whole" > "$dir/recipes/half/about"
printf '%s\n' 'usr/lib/lib*.so.*' usr/lib/half/data > "$dir/recipes/half/paths"
ok "build a package with a part" build whole
ok "directories of a part keep their rights" sh -c "zstd -dcq '$repo'/half-*.zst | tar -tv | grep -q '^drwxr-x--- .*usr/lib/half/\$'"
no "a part cannot be built alone" build half
index; e update
ok "install a package with its part" e install whole
ok "part is installed" [ "$(cat "$root/usr/lib/libhalf.so.1")" = half ]
ok "backslash in a file name" e check whole
e files whole
ok "backslash is listed" says "odd"
no "file is only in the part" says libhalf
ok "remove both" e remove whole half
# A server whose packages are in several places, only PLACE has them
mkdir "$dir/places"
cat > "$dir/places/curl" <<'EOF'
#!/bin/sh
for last; do :; done
while [ "$1" != -o ]; do shift; done
echo "$last" >> "$PLACES/asked"
case $last in
"http://places.example$PLACE/"*.zst) cp "$PLACES/../repo/${last##*/}" "$2" ;;
*) echo "404 for $last" >&2; exit "${CODE:-22}" ;;
esac
EOF
chmod 755 "$dir/places/curl"
cp "$root/etc/emperor/emperor.conf" "$dir/emperor.conf"
printf 'channel=rolling\nserver=http://places.example\n' > "$root/etc/emperor/emperor.conf"
places() {
	place=$1; shift
	: > "$dir/places/asked"
	rm -f "$root"/var/cache/emperor/*.zst
	PATH=$dir/places:$PATH PLACES=$dir/places PLACE=$place e "$@"
}
asked() { [ "$(wc -l < "$dir/places/asked")" = "$1" ]; }
ok "packages from the first place" places "" install whole
ok "nothing else is asked" asked 2
e remove whole half
ok "packages from the third place" places -3 install whole
ok "they are installed" [ "$(cat "$root/usr/bin/whole")" = whole ]
ok "the next package is looked for in the same place first" asked 4
e remove whole half
no "a package that is nowhere" places -nowhere install whole
ok "emperor names it" says "cannot fetch"
ok "and the first address" says "404 for http://places.example/"
ok "every place is asked once" asked 9
export CODE=6
no "without a network no other place is asked" places -3 install whole
ok "it ends at once" asked 1
unset CODE
mv "$dir/emperor.conf" "$root/etc/emperor/emperor.conf"

no "unknown package" e install nothing
no "an empty name is not a package" e install ""
ok "and emperor says so" says "not the name of a package"
no "two names in one word" e install "whole half"
no "list with an unknown option" e list --other
no "list with more words" e list whole
no "update with more words" e update whole
if sh "$top/emperor/emperor" install whole --root "$root" --yes > "$dir/out" 2>&1 < /dev/null; then r=0; else r=1; fi
result $r "options after the command"
no "a word after -- is not an option" e search -- -y
ok "but a text" says "nothing found"
ok "a name given twice is removed once" e remove whole whole half
ok "and only once in the messages" [ "$(grep -c '^Removing whole' "$dir/out")" = 1 ]
no "nothing is left of it" [ -e "$root/usr/bin/whole" ]
ok "history of the part" e history half
ok "history knows the installation" says "^[-0-9]* [:0-9]* installed half 2.0-1$"
ok "history knows the removal" says "^[-0-9]* [:0-9]* removed half 2.0-1$"
no "history shows only this package" says whole
no "history of an unknown package" e history nothing
ok "search on an empty system" e search "package lib"
ok "install the first package" e install clash
ok "install shows the version" says "clash 1.0-1"
ok "remove the only package" e remove clash
ok "the only package is gone" [ ! -e "$root/usr/bin/app" ]
no "missing dependency" e install broken
ok "missing dependency is named" says "missing (needed by broken)"
ok "install with dependencies" e install app
ok "dependency is installed" [ -f "$root/usr/lib/lib/data" ]
ok "link is installed" [ "$(readlink "$root/usr/lib/lib/link")" = data ]
ok "special rights are kept" [ "$(stat -c %a "$root/usr/bin/app")" = 4755 ]
ok "directory rights are kept" [ "$(stat -c %a "$root/usr/share/app/private")" = 700 ]
ok "no leftovers in the root" [ ! -e "$root/.emperor" ]
ok "stage is empty" [ ! -e "$root/usr/.emperor" ]
ok "check finds no change" e check
ok "install again does nothing" e install app
ok "install again says so" says "Already installed"
e list
ok "list marks dependencies" says "lib 1.0-1 (dependency)"
ok "show the version" e --version
[ ! -f "$top/recipes/emperor/version" ] || ok "which is the one of the package" [ "$(cat "$dir/out")" = "emperor $(cat "$top/recipes/emperor/version")" ]
ok "owns" e owns /usr/bin/app
ok "owns names the package" says "^app$"
no "owns with a foreign file" e owns /usr/bin/none
sh "$top/emperor/emperor" --root / owns /bin > "$dir/out" 2>&1
no "owns understands files in the root directory" says "//"
# As a user that may not read everything
user() {
	if [ "$(id -u)" = 0 ]; then chroot --userspec=65534:65534 / /usr/bin/env "PATH=$PATH" sh "$top/emperor/emperor" --root "$root" "$@"
	else sh "$top/emperor/emperor" --root "$root" "$@"; fi > "$dir/out" 2>&1
}
chmod 755 "$dir"
ok "check as a user" user check app
chmod 700 "$root/etc/app"; [ "$(id -u)" = 0 ] || chmod 0 "$root/etc/app"
no "check does not hide what it cannot read" user check app
ok "and says so" says "only root can read"
no "but does not call it missing" says "missing"
chmod 755 "$root/etc/app"
e files app
ok "files" says "^/etc/app/a.conf$"
ok "search" e search "PACKAGE LIB"
no "search without result" e search xyz
ok "info" e info app
no "info of an unknown package" e info nothing

no "conflict is refused" e install clash
ok "conflict names both packages" says "belongs to app and clash"
ok "file is unchanged after a conflict" grep -q app "$root/usr/bin/app"

echo mine > "$root/etc/app/a.conf"
ln -sfn mine "$root/etc/app/link"
recipe lib 1.1 base <<'EOF'
mkdir -p "$1/usr/lib/lib"
echo two > "$1/usr/lib/lib/data"
EOF
recipe app 1.1 lib <<'EOF'
mkdir -p "$1/usr/bin" "$1/etc/app" "$1/usr/lib/lib"
echo app2 > "$1/usr/bin/app"
echo 2 > "$1/etc/app/a.conf"
echo 2 > "$1/etc/app/b.conf"
ln -s two "$1/etc/app/link"
echo moved > "$1/usr/lib/lib/old file"
EOF
build lib; build app; index
ok "update shows upgrades" e update
ok "number of upgrades" says "2 packages can be upgraded"
ok "upgrade" e upgrade
ok "new content" [ "$(cat "$root/usr/lib/lib/data")" = two ]
ok "file can move to another package" [ "$(cat "$root/usr/lib/lib/old file")" = moved ]
ok "old link is gone" [ ! -L "$root/usr/lib/lib/link" ]
ok "old directory is gone" [ ! -d "$root/usr/share/app" ]
ok "changed setting is kept" [ "$(cat "$root/etc/app/a.conf")" = mine ]
ok "new setting is next to it" [ "$(cat "$root/etc/app/a.conf.new")" = 2 ]
ok "changed link is kept" [ "$(readlink "$root/etc/app/link")" = mine ]
ok "new link is next to it" [ "$(readlink "$root/etc/app/link.new")" = two ]
ok "unchanged setting is updated" [ "$(cat "$root/etc/app/b.conf")" = 2 ]
ok "nothing left to upgrade" e upgrade
no "check reports the changed setting" e check app
ok "check names the file" says "changed /etc/app/a.conf"

mkdir -p "$root/boot/marder" "$root/boot/loader/entries"; echo old > "$root/boot/marder/linux.efi"
printf 'title Marder\nlinux /marder/linux.efi\ninitrd /marder/initramfs.img\n' > "$root/boot/loader/entries/marder.conf"
echo first > "$root/boot/marder/initramfs.img"
recipe kernel 1.0 "" <<'EOF'
mkdir -p "$1/usr/lib/modules/1.0/kernel"
echo new > "$1/usr/lib/modules/1.0/vmlinuz"
EOF
build kernel; index; e update
ok "install a kernel" e install kernel
ok "the new kernel is started" [ "$(cat "$root/boot/marder/linux.efi")" = new ]
ok "the old kernel is kept" [ "$(cat "$root/boot/marder/previous.efi")" = old ]
ok "the old kernel is in the menu" grep -q '^linux /marder/previous.efi' "$root/boot/loader/entries/marder-previous.conf"
ok "the old initramfs is kept" [ "$(cat "$root/boot/marder/previous.img")" = first ]
ok "the old kernel uses it" grep -q '^initrd /marder/previous.img' "$root/boot/loader/entries/marder-previous.conf"

if sh "$top/emperor/emperor" -y --root "" remove app > "$dir/out" 2>&1; then r=1; else r=0; fi
says "root needs a directory" || r=1
result $r "an empty name for --root is refused"
no "essential package stays" e remove base
no "needed package stays" e remove lib
ok "remove" e remove app
ok "program is gone" [ ! -e "$root/usr/bin/app" ]
ok "changed setting survives" [ "$(cat "$root/etc/app/a.conf")" = mine ]
ok "autoremove" e autoremove
ok "unused dependency is gone" [ ! -e "$root/usr/lib/lib" ]
ok "essential package survives autoremove" [ -f "$root/usr/bin/base" ]
no "essential package stays when nothing needs it" e remove base
ok "and the reason is right" says "essential"

echo foreign > "$root/usr/bin/app"
no "foreign file is not replaced" e install app
ok "foreign file is unchanged" [ "$(cat "$root/usr/bin/app")" = foreign ]
ok "foreign file is replaced on request" e --overwrite install app
ok "setting from before is kept" [ "$(cat "$root/etc/app/a.conf")" = mine ]

e remove app
mkdir -p "$root/var/lib/emperor/pending/app"
zstd -dcq "$repo"/app-1.1-*.zst | tar -xOf - ./.emperor/files > "$root/var/lib/emperor/pending/app/files"
echo half > "$root/usr/bin/app"
ok "interrupted installation can be repeated" e install app
ok "interrupted installation is complete" [ "$(cat "$root/usr/bin/app")" = app2 ]

# half NAME VERSION: like the start of a first installation that was interrupted
half() {
	mkdir -p "$root/var/lib/emperor/pending"
	zstd -dcq "$repo/$1-$2-"*.zst | tar -xf - -C "$dir" ./.emperor
	mv "$dir/.emperor" "$root/var/lib/emperor/pending/$1"
}
e remove app; e autoremove
half app 1.1; half lib 1.1
: > "$root/var/lib/emperor/pending/lib/auto"
ok "upgrade finishes an interrupted first installation" e upgrade
ok "the program is there" [ "$(cat "$root/usr/bin/app")" = app2 ]
e list
ok "it still counts as wanted" grep -q '^app [^ ]*$' "$dir/out"
ok "its dependency still counts as one" grep -q '^lib .*(dependency)$' "$dir/out"
ok "nothing is pending" [ -z "$(ls "$root/var/lib/emperor/pending" | grep -v old-modules)" ]
half app 1.1; mv "$root/var/lib/emperor/pending/app" "$root/var/lib/emperor/pending/ghost"
echo ghost > "$root/usr/bin/ghost"
printf 'f\t0\t/usr/bin/ghost\n' > "$root/var/lib/emperor/pending/ghost/files"
ok "a package that is gone does not stop the upgrade" e upgrade
ok "emperor names it" says "ghost was not installed completely"
ok "it can be removed" e remove ghost
no "with its files" [ -e "$root/usr/bin/ghost" ]
no "a path is not a name" e remove ../installed/app

mkdir -p "$root/var/lib/emperor/pending/app" "$root/usr/share/later"
printf "f\t0\t/usr/share/later/file\nd\t755\t/usr/share/later\n" > "$root/var/lib/emperor/pending/app/files"
echo later > "$root/usr/share/later/file"
ok "remove after an interrupted upgrade" e remove app
ok "files of the interrupted upgrade are gone" [ ! -e "$root/usr/share/later" ]
ok "its record is gone" [ ! -e "$root/var/lib/emperor/pending/app" ]

printf "#!/bin/sh\necho run >> /ran\n" > "$root/usr/bin/ldconfig"
chmod 755 "$root/usr/bin/ldconfig"
mkdir -p "$root/bin"; cp /bin/busybox "$root/bin/sh"; cp -R /lib "$root/lib"
echo /usr/lib/libx.so.1 > "$root/var/lib/emperor/changed"
e install base
ok "work left by an interruption is done" [ -s "$root/ran" ]
ok "and only once" [ ! -e "$root/var/lib/emperor/changed" ]
mv "$root/usr/bin/ldconfig" "$dir/ldconfig"
printf "#!/bin/sh\nexit 1\n" > "$root/usr/bin/ldconfig"; chmod 755 "$root/usr/bin/ldconfig"
echo /usr/lib/libx.so.1 > "$root/var/lib/emperor/changed"
no "work that fails is an error" e install base
ok "emperor names it" says "ldconfig failed"
ok "and remembers it" [ -s "$root/var/lib/emperor/changed" ]
mv "$dir/ldconfig" "$root/usr/bin/ldconfig"
ok "the next run does it" e install base
ok "and forgets it then" [ ! -e "$root/var/lib/emperor/changed" ]
printf "#!/bin/sh\nexit 73\n" > "$root/usr/bin/systemd-tmpfiles"; chmod 755 "$root/usr/bin/systemd-tmpfiles"
echo /usr/lib/tmpfiles.d/x.conf > "$root/var/lib/emperor/changed"
ok "a line that tmpfiles cannot carry out is no error" e install base
rm -f "$root/usr/bin/systemd-tmpfiles"
for program in update-mime-database glib-compile-schemas update-desktop-database; do
	printf '#!/bin/sh\necho "%s $*" >> /desktop\n' "$program" > "$root/usr/bin/$program"
	chmod 755 "$root/usr/bin/$program"
done
printf '%s\n' /usr/share/mime/packages/x.xml /usr/share/applications/x.desktop > "$root/var/lib/emperor/changed"
ok "lists for the desktop are made" e install base
ok "file types" grep -qx "update-mime-database /usr/share/mime" "$root/desktop"
ok "programs for them" grep -qx "update-desktop-database -q /usr/share/applications" "$root/desktop"
no "settings only if they changed" grep -q schemas "$root/desktop"
echo /usr/share/glib-2.0/schemas/x.gschema.xml > "$root/var/lib/emperor/changed"
e install base
ok "settings" grep -qx "glib-compile-schemas /usr/share/glib-2.0/schemas" "$root/desktop"
rm -f "$root/desktop" "$root/usr/bin/update-mime-database" "$root/usr/bin/glib-compile-schemas" "$root/usr/bin/update-desktop-database"
printf "#!/bin/sh\necho second > /boot/marder/initramfs.img\n" > "$root/usr/bin/marder-initramfs"
chmod 755 "$root/usr/bin/marder-initramfs"
echo /usr/bin/other > "$root/var/lib/emperor/changed"
e install base
ok "other programs do not renew the initramfs" [ "$(cat "$root/boot/marder/initramfs.img")" = first ]
echo /usr/bin/cryptsetup > "$root/var/lib/emperor/changed"
e install base
ok "a new cryptsetup renews the initramfs" [ "$(cat "$root/boot/marder/initramfs.img")" = second ]
ok "the one of the previous kernel stays" [ "$(cat "$root/boot/marder/previous.img")" = first ]
rm -f "$root/boot/marder/initramfs.img"
echo /usr/lib/libx.so.1 > "$root/var/lib/emperor/changed"
e install base
ok "a system without encryption gets no initramfs" [ ! -e "$root/boot/marder/initramfs.img" ]
rm -f "$root/usr/bin/marder-initramfs"
loader=$root/usr/lib/systemd/boot/efi; mkdir -p "$loader" "$root/boot/EFI/BOOT"
started=$root/boot/EFI/BOOT/BOOTX64.EFI
echo '#### LoaderInfo: systemd-boot 2 ####' > "$loader/systemd-bootx64.efi"
echo '#### LoaderInfo: systemd-boot 1 ####' > "$started"
renew() { echo "$1" > "$root/var/lib/emperor/changed"; e install base; }
renew /usr/bin/other
ok "the boot loader stays when it did not change" grep -q 'boot 1' "$started"
renew /usr/lib/systemd/boot/efi/systemd-bootx64.efi
ok "a new boot loader is copied" cmp "$loader/systemd-bootx64.efi" "$started"
echo "other loader" > "$started"
renew /usr/lib/systemd/boot/efi/systemd-bootx64.efi
ok "another boot loader is left alone" grep -q other "$started"
rm "$started"
renew /usr/lib/systemd/boot/efi/systemd-bootx64.efi
ok "nothing is added where there is none" [ ! -e "$started" ]
rm -r "$loader" "$root/boot/EFI"
ln -s "$dir/outside" "$root/usr/share/app"; mkdir "$dir/outside"
recipe outside 1.0 "" <<'EOF'
mkdir -p "$1/usr/share/app"
echo out > "$1/usr/share/app/file"
EOF
build outside; index; e update
no "link out of the root is refused" e install outside
ok "because of the link" says "leads out of"
ok "nothing is written outside" [ ! -e "$dir/outside/file" ]
rm -f "$root/usr/share/app"
e install app

e remove app; e clean
file=$(ls "$repo"/app-1.1-*.zst)
cp "$file" "$dir/good"; echo x >> "$file"
no "package with a wrong checksum is refused" e install app
ok "because of the checksum" says "wrong checksum: app"
ok "nothing is installed from it" [ ! -e "$root/usr/bin/app" ]
cp "$dir/good" "$file"
mkdir "$dir/local"; cp "$file" "$dir/local/"
no "local file needs --unsigned" e install "$dir/local/${file##*/}"
ok "local file with --unsigned" e --unsigned install "$dir/local/${file##*/}"

index stable
ok "change the channel" e channel stable
no "the index of the other channel is not used" e upgrade
ok "emperor asks for an update" says "run emperor update first"
no "not for a new package either" e install whole
ok "removing works without it" e remove app
ok "update from the other channel" e update
e install app
no "unknown channel" e channel other
if sh "$top/emperor/emperor" --root "$root" remove app > "$dir/out" 2>&1 < /dev/null; then r=1; else r=0; fi
result $r "no answer means no"
ok "package is still there" [ -f "$root/usr/bin/app" ]
( exec 9> "$root/var/lib/emperor/lock"; flock -n 9; e remove app ); r=$?
ok "second emperor has to wait" [ "$r" != 0 ]

# The channel is stable here
publish() {
	for p; do build "$p" || return 1; done
	index stable && e update
}

# newest VERSION OLDER, both are in the repository
newest() {
	rm -f "$repo"/number-*
	for v; do echo "$v" > "$dir/recipes/number/version"; build number; done
	index stable
	[ "$(awk -F '\t' '$1 == "number" { print $2 }' "$repo/index")" = "$1-1" ]
}
recipe number 1.0 "" <<'EOF'
mkdir -p "$1/usr/share/number"
EOF
for pair in "1.10 1.9" "2.13p1 2.13" "1.9.17p2 1.9.17" "1.9.17p10 1.9.17p9" "10.6p2 10.6p1" \
	"10.10p1 10.6p2" "3.8a 3.8" "3.9 3.8a" "2026f 2026e" "2027a 2026f" "20260101 20250605" "2.0 2.0~rc1"; do
	# shellcheck disable=SC2086
	ok "${pair% *} is newer than ${pair#* }" newest $pair
done
rm -f "$repo"/number-*
echo 1.0 > "$dir/recipes/number/version"
for release in 9 10; do echo $release > "$dir/recipes/number/release"; build number; done
index stable
ok "release 10 is newer than release 9" grep -q "^number$(printf '\t')1.0-10$(printf '\t')" "$repo/index"
rm -f "$repo"/number-*

recipe names 1.0 "" <<'EOF'
mkdir -p "$1/usr/share/names"
cd "$1/usr/share/names"
for name in "a b" " first" "last " "*" "[x]" "-rf" "\$HOME" "it's" "odd\\x2dname"; do echo "$name" > "./$name"; done
EOF
ok "build a package with unusual file names" publish names
ok "install it" e install names
ok "check it" e check names
ok "owns with a space at the end" e owns "/usr/share/names/last "
ok "owns with a backslash" e owns '/usr/share/names/odd\x2dname'
echo keep > "$root/usr/share/names/neighbour"
ok "remove it" e remove names
ok "only its files are gone" [ "$(ls -A "$root/usr/share/names")" = neighbour ]
rm -rf "$root/usr/share/names"

recipe twins 1.0 "" <<'EOF'
mkdir -p "$1/usr/bin" "$1/usr/share/twins"
echo twin > "$1/usr/bin/twin"
chmod 6755 "$1/usr/bin/twin"
ln "$1/usr/bin/twin" "$1/usr/share/twins/twin"
EOF
publish twins
ok "install hard links" e install twins
ok "hard links stay connected" [ "$root/usr/bin/twin" -ef "$root/usr/share/twins/twin" ]
ok "files belong to root" [ "$(stat -c %u:%g "$root/usr/bin/twin")" = 0:0 ]
recipe twins 2.0 "" <<'EOF'
mkdir -p "$1/usr/bin" "$1/usr/share/twins"
echo twin2 > "$1/usr/bin/twin"
chmod 4755 "$1/usr/bin/twin"
ln "$1/usr/bin/twin" "$1/usr/share/twins/twin"
chmod 700 "$1/usr/share/twins"
EOF
publish twins
ok "upgrade hard links" e upgrade
ok "hard links are still connected" [ "$root/usr/bin/twin" -ef "$root/usr/share/twins/twin" ]
ok "new special rights" [ "$(stat -c %a "$root/usr/bin/twin")" = 4755 ]
ok "new directory rights" [ "$(stat -c %a "$root/usr/share/twins")" = 700 ]

# forge LINE, adds a line to the list of files of a package
forge() {
	rm -rf "$dir/forge"; mkdir "$dir/forge"
	zstd -dcq "$repo"/twins-2.0-*.zst | tar -xpf - -C "$dir/forge"
	sed -i 's/^name: .*/name: forged/' "$dir/forge/.emperor/info"
	rm -f "$dir/forge/usr/bin/twin"; echo forged > "$dir/forge/usr/bin/forged"
	mv "$dir/forge/usr/share/twins" "$dir/forge/usr/share/forged"; rm -f "$dir/forge/usr/share/forged/twin"
	{
		printf 'd\t755\t/usr\nd\t755\t/usr/bin\nd\t755\t/usr/share\nd\t700\t/usr/share/forged\n'
		printf 'f\t%s\t/usr/bin/forged\n' "$(sha256sum < "$dir/forge/usr/bin/forged" | cut -d ' ' -f 1)"
		printf "$1"
	} > "$dir/forge/.emperor/files"
	tar -cf - -C "$dir/forge" . | zstd -qf -o "$dir/local/forged.emperor.tar.zst"
}
forge ''
ok "package with a right list" e --unsigned install "$dir/local/forged.emperor.tar.zst"
e remove forged
forge 'f\t0\t/usr/share/../../outside\n'
no "list with .. is refused" e --unsigned install "$dir/local/forged.emperor.tar.zst"
forge 'f\t0\t/usr/share/later-from-user\n'
no "list with a file that is not in the package is refused" e --unsigned install "$dir/local/forged.emperor.tar.zst"
forge ''; sed -i '/bin\/forged/d' "$dir/forge/.emperor/files"
tar -cf - -C "$dir/forge" . | zstd -qf -o "$dir/local/forged.emperor.tar.zst"
no "file that is not in the list is refused" e --unsigned install "$dir/local/forged.emperor.tar.zst"
ok "nothing of it is installed" [ ! -e "$root/usr/bin/forged" ]
ok "no stage is left after a refusal" [ ! -e "$root/usr/.emperor" ]
no "conflict with app" e install clash
ok "no stage is left after a conflict" [ ! -e "$root/usr/.emperor" ]

recipe shape 1.0 "" <<'EOF'
mkdir -p "$1/usr/share/shape/a" "$1/usr/share/shape/c" "$1/usr/share/shape/f"
cd "$1/usr/share/shape"
echo 1 > a/file; ln -s c b; echo 1 > c/file; echo 1 > d; echo 1 > f/x
EOF
publish shape; e install shape
recipe shape 2.0 "" <<'EOF'
mkdir -p "$1/usr/share/shape/g" "$1/usr/share/shape/b" "$1/usr/share/shape/d"
cd "$1/usr/share/shape"
ln -s g a; echo 2 > g/file; echo 2 > b/file; echo 2 > d/new; echo 2 > f
EOF
publish shape
echo foreign > "$root/usr/share/shape/a/mine"
no "directory with a foreign file does not become a link" e upgrade
ok "the foreign file is still there" [ -f "$root/usr/share/shape/a/mine" ]
rm -f "$root/usr/share/shape/a/mine"
ok "directories, links and files change their type" e upgrade
ok "directory became a link" [ "$(readlink "$root/usr/share/shape/a")" = g ]
ok "file behind the new link is there" [ "$(cat "$root/usr/share/shape/g/file")" = 2 ]
ok "link became a directory" [ ! -L "$root/usr/share/shape/b" ]
ok "file in the new directory" [ "$(cat "$root/usr/share/shape/b/file")" = 2 ]
ok "target of the old link is gone" [ ! -e "$root/usr/share/shape/c" ]
ok "file became a directory" [ -f "$root/usr/share/shape/d/new" ]
ok "directory became a file" [ -f "$root/usr/share/shape/f" ]
ok "check after the change of types" e check shape
e remove shape
ok "nothing of it is left" [ ! -e "$root/usr/share/shape" ]

recipe give 1.0 "" <<'EOF'
mkdir -p "$1/etc" "$1/usr/share/give"
echo 1 > "$1/etc/given.conf"
echo 1 > "$1/usr/share/give/data"
EOF
recipe take 1.0 "" <<'EOF'
mkdir -p "$1/usr/share/take"
echo 1 > "$1/usr/share/take/data"
EOF
publish give take; e install give take
recipe give 2.0 "" <<'EOF'
mkdir -p "$1/usr/share/give"
echo 2 > "$1/usr/share/give/data"
EOF
recipe take 2.0 "" <<'EOF'
mkdir -p "$1/etc" "$1/usr/share/take"
echo 2 > "$1/etc/given.conf"
EOF
publish give take
ok "a setting moves to another package" e upgrade
ok "the unchanged setting is updated" [ "$(cat "$root/etc/given.conf")" = 2 ]
ok "it is not seen as changed" [ ! -e "$root/etc/given.conf.new" ]
e owns /etc/given.conf
ok "it belongs to the other package" says "^take$"

recipe changing 1.0 first <<'EOF'
mkdir -p "$1/usr/share/changing"
EOF
for p in first second; do
	recipe $p 1.0 "" <<'EOF'
mkdir -p "$1/usr/share/$name"
EOF
done
publish first second changing; e install changing
recipe changing 2.0 second <<'EOF'
mkdir -p "$1/usr/share/changing"
EOF
publish changing
ok "upgrade with other dependencies" e upgrade
e list
ok "the new dependency is marked" says "second 1.0-1 (dependency)"
e autoremove; e list
no "the old dependency is removed" says "^first "
ok "the new dependency stays" says "^second "
ok "essential package stays" says "^base "

# The name of a new setting is a directory, so the second package cannot be finished
recipe oldlib 1.0 "" <<'EOF'
mkdir -p "$1/usr/lib"
echo 1 > "$1/usr/lib/libold.so.1"
EOF
recipe olduser 1.0 oldlib <<'EOF'
mkdir -p "$1/etc"
echo 1 > "$1/etc/olduser.conf"
EOF
publish oldlib olduser; e install olduser
recipe oldlib 2.0 "" <<'EOF'
mkdir -p "$1/usr/lib"
echo 2 > "$1/usr/lib/libold.so.2"
EOF
recipe olduser 2.0 oldlib <<'EOF'
mkdir -p "$1/etc"
echo 2 > "$1/etc/olduser.conf"
EOF
publish oldlib olduser
echo mine > "$root/etc/olduser.conf"; mkdir "$root/etc/olduser.conf.new"
no "upgrade stops in the middle" e upgrade
ok "old library stays until all programs are new" [ -f "$root/usr/lib/libold.so.1" ]
ok "no stage is left after an error" [ ! -e "$root/usr/.emperor" ]
rmdir "$root/etc/olduser.conf.new"
ok "upgrade can be repeated" e upgrade
ok "old library is gone now" [ ! -e "$root/usr/lib/libold.so.1" ]
ok "new library is there" [ -f "$root/usr/lib/libold.so.2" ]
ok "new setting is next to the changed one" [ "$(cat "$root/etc/olduser.conf.new")" = 2 ]
ok "no pending record is left" [ -z "$(ls -A "$root/var/lib/emperor/pending")" ]

# A new package needs a newer library, the other programs with this library must not stay behind
for v in 1 2; do
	recipe sharelib $v.0 "" <<EOF
mkdir -p "\$1/usr/lib"
echo $v > "\$1/usr/lib/libshare.so.$v"
EOF
	recipe shareuser $v.0 sharelib <<EOF
mkdir -p "\$1/usr/bin"
echo $v > "\$1/usr/bin/shareuser"
EOF
	publish sharelib shareuser
	[ $v = 2 ] || e install shareuser
done
recipe sharenew 1.0 sharelib <<'EOF'
mkdir -p "$1/usr/bin"
echo 1 > "$1/usr/bin/sharenew"
EOF
publish sharenew
ok "install a package that needs a newer library" e install sharenew
ok "the other program with this library is new too" [ "$(cat "$root/usr/bin/shareuser")" = 2 ]

# Version 2 was interrupted, then version 3 comes
recipe skip 1.0 "" <<'EOF'
mkdir -p "$1/etc" "$1/usr/share/skip"
echo 1 > "$1/etc/skip.conf"
echo 1 > "$1/usr/share/skip/one"
EOF
publish skip; e install skip
mkdir -p "$root/var/lib/emperor/pending/skip"
echo 2 > "$root/etc/skip.conf"; echo 2 > "$root/usr/share/skip/two"
printf 'f\t%s\t/etc/skip.conf\nf\t0\t/usr/share/skip/two\nd\t755\t/usr/share/skip\n' \
	"$(sha256sum < "$root/etc/skip.conf" | cut -d ' ' -f 1)" > "$root/var/lib/emperor/pending/skip/files"
recipe skip 3.0 "" <<'EOF'
mkdir -p "$1/etc" "$1/usr/share/skip"
echo 3 > "$1/etc/skip.conf"
echo 3 > "$1/usr/share/skip/three"
EOF
publish skip
ok "upgrade past an interrupted version" e upgrade
ok "only files of the newest version are there" [ "$(ls "$root/usr/share/skip")" = three ]
ok "its setting is not seen as changed" [ "$(cat "$root/etc/skip.conf")" = 3 ]
ok "no second setting is left" [ ! -e "$root/etc/skip.conf.new" ]
mv "$root/usr/share/skip" "$dir/skip"; ln -s "$dir/skip" "$root/usr/share/skip"
ok "remove a package whose directory leads out of the root" e remove skip
ok "nothing is deleted outside" [ -f "$dir/skip/three" ]
rm -f "$root/usr/share/skip"

# No to the question must not change the mark of a dependency
recipe need 1.0 "" <<'EOF'
mkdir -p "$1/usr/share/need"
EOF
recipe user 1.0 need <<'EOF'
mkdir -p "$1/usr/share/user"
EOF
publish need user; e install user
sh "$top/emperor/emperor" --root "$root" install need first > "$dir/out" 2>&1 < /dev/null
e list
ok "no keeps the mark of a dependency" says "need 1.0-1 (dependency)"
e install need; e list
ok "asking for it removes the mark" says "^need 1.0-1$"
e remove user need

mv "$root/var/lib/emperor/installed/twins" "$root/var/lib/emperor/ready"
ok "record that was being exchanged is found" e install twins
ok "and nothing is installed again" says "Already installed"

for v in 1.0 2.0; do
	recipe glibc $v "" <<'EOF'
mkdir -p "$1/usr/share/glibc"
echo $version > "$1/usr/share/glibc/version"
EOF
	recipe early $v glibc <<'EOF'
mkdir -p "$1/usr/share/early"
EOF
	build glibc; build early
	if [ $v = 1.0 ]; then index stable; e update; e install early; fi
done
index stable; e update
last() { [ "$(sed -n 's/^Installing \([^ ]*\) .*/\1/p' "$dir/out" | tail -n 1)" = "$1" ]; }
ok "upgrade glibc" e upgrade
ok "a newer glibc comes first" last early
rm -f "$repo"/glibc-2.0-* "$repo"/early-2.0-*
index stable; e update
ok "go back to an older glibc" e upgrade
ok "an older glibc comes last" last glibc
e history glibc
ok "history shows the way there" says "changed glibc 1.0-1 -> 2.0-1$"
ok "history shows the way back" says "changed glibc 2.0-1 -> 1.0-1$"
ok "the older glibc is installed" [ "$(cat "$root/usr/share/glibc/version")" = 1.0 ]

for v in 1.1 1.2; do
	recipe kernel $v "" <<'EOF'
mkdir -p "$1/usr/lib/modules/$version/kernel"
echo "$version" > "$1/usr/lib/modules/$version/vmlinuz"
echo "$version" > "$1/usr/lib/modules/$version/kernel/net.ko"
EOF
	publish kernel
	ok "upgrade the kernel to $v" e upgrade
	ok "kernel $v is started" [ "$(cat "$root/boot/marder/linux.efi")" = $v ]
	[ $v != 1.1 ] || ok "modules of the fallback kernel 1.0 stay" [ -f "$root/usr/lib/modules/1.0/vmlinuz" ]
done
ok "modules of the fallback kernel 1.1 stay" [ -f "$root/usr/lib/modules/1.1/kernel/net.ko" ]
ok "modules of the kernel before it are gone" [ ! -e "$root/usr/lib/modules/1.0" ]
rm -f "$repo"/kernel-1.2-*
index stable; e update
ok "go back to the fallback kernel" e upgrade
ok "its modules are there" [ -f "$root/usr/lib/modules/1.1/kernel/net.ko" ]

# Capabilities of files, where the tools for them exist
if command -v setcap getcap >/dev/null && tar --version 2>/dev/null | grep -q GNU; then
	recipe caps 1.0 "" <<'EOF'
install -D -m 755 /dev/null "$1/usr/bin/caps"
setcap cap_net_raw=ep "$1/usr/bin/caps"
EOF
	ok "build a program with capabilities" publish caps
	ok "install a program with capabilities" e install caps
	ok "the capabilities are kept" [ "$(getcap "$root/usr/bin/caps")" = "$root/usr/bin/caps cap_net_raw=ep" ]
	ok "the package with them is complete" e check caps
	e remove caps
else
	echo "SKIPPED file capabilities, setcap or GNU tar is missing"
fi

# The machine stops before, while and after the files are replaced
mkdir "$dir/stop"
cat > "$dir/stop/sync" <<'EOF'
#!/bin/sh
n=$(($(cat "$COUNT") - 1)); echo "$n" > "$COUNT"
[ "$n" != 0 ] || kill -9 $PPID
EOF
chmod 755 "$dir/stop/sync"
for n in 0 1 2; do
	recipe crash $((n + 1)).0 "" <<'EOF'
mkdir -p "$1/usr/share/crash"
echo "$version" > "$1/usr/share/crash/$version"
EOF
	publish crash
	[ $n != 0 ] || { e install crash; continue; }
	echo $n > "$dir/count"
	(export PATH="$dir/stop:$PATH" COUNT="$dir/count"; e upgrade)
	ok "emperor is killed at point $n" [ $? = 137 ]
	ok "the upgrade can be repeated" e upgrade
	ok "only the new files are there" [ "$(ls "$root/usr/share/crash")" = $((n + 1)).0 ]
	ok "the package is complete" e check crash
done

# The shell reads the script while the package replaces it
recipe self 1.0 "" <<'EOF'
install -D -m 755 "$recipe/script" "$1/usr/bin/self"
EOF
cp "$top/emperor/emperor" "$dir/recipes/self/script"
publish self; e install self
echo 2.0 > "$dir/recipes/self/version"
yes 'exit 99' | head -n 5000 > "$dir/recipes/self/script"
publish self
ok "emperor replaces itself" sh -c 'sh "$1/usr/bin/self" --root "$1" -y upgrade > "$2" 2>&1 < /dev/null' - "$root" "$dir/out"
ok "the new script is there" grep -q "exit 99" "$root/usr/bin/self"
ok "nothing left after replacing itself" e upgrade
ok "and says so" says "up to date"

cp "$repo/index" "$dir/index.old"; cp "$repo/index.sig" "$dir/index.old.sig"
sleep 1; index stable; e update
e channel rolling; index rolling
ok "update from the first channel again" e update
e channel stable
cp "$dir/index.old" "$repo/index"; cp "$dir/index.old.sig" "$repo/index.sig"
no "older index is refused after two changes of the channel" e update
ok "because of its age" says "older index"
index stable
: > "$root/var/lib/emperor/index"
ok "an empty index after a power loss is replaced" e update

recipe signal 1.0 "" <<'EOF'
mkdir -p "$1/usr/share/signal"
echo a > "$1/usr/share/signal/a"
echo b > "$1/usr/share/signal/b"
EOF
build signal; index stable; e update
mkdir "$dir/signalbin"
cat > "$dir/signalbin/mv" <<'EOF'
#!/bin/sh
case " $* " in *" -f -t "*) touch "$SIGNALS"; for id in $PPID $$; do kill -INT "$id"; kill -HUP "$id"; kill -TERM "$id"; done ;; esac
PATH=${PATH#*:}
exec mv "$@"
EOF
chmod 755 "$dir/signalbin/mv"
signals() { (export SIGNALS="$dir/signals" PATH="$dir/signalbin:$PATH"; e install signal); }
ok "signals do not stop the exchange of files" signals
ok "the signals were sent" [ -e "$dir/signals" ]
ok "all files are there after them" e check signal

printf 'server=file://%s' "$repo" > "$root/etc/emperor/emperor.conf"
ok "change the channel in a file without a last line break" e channel stable
ok "the server is still correct" grep -Fqx "server=file://$repo" "$root/etc/emperor/emperor.conf"
rm "$root/etc/emperor/emperor.conf"
ok "change the channel without a file" e channel stable
ok "the file is there" grep -qx channel=stable "$root/etc/emperor/emperor.conf"

echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
