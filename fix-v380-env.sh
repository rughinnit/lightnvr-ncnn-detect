#!/bin/sh
# fix-v380-env.sh
#
# The env file ended with a stray CR line, so `. /etc/v380decoder/v380.env`
# assigned the password and then returned failure ("\r: not found"). Any script
# running under set -e aborted on that. This rewrites the file as a single clean
# LF line, keeping mode 600 and ownership root.
#
#   sudo sh /home/axioo/objdet/fix-v380-env.sh
set -eu

FILE=/etc/v380decoder/v380.env
TS=$(date +%Y%m%d%H%M%S)

printf 'fix-v380-env.sh (%s)\n\n' "$(md5sum "$0" | cut -d' ' -f1)"
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run with sudo"
[ -f "$FILE" ] || die "$FILE not found"

echo "1. before (secret masked)"
sed 's/=.*/=XXX/' "$FILE" | cat -A | sed 's/^/   /'

echo "2. backup -> /root/v380.env.bak.$TS"
cp -p "$FILE" "/root/v380.env.bak.$TS"

echo "3. rewriting"
tr -d '\r' < "$FILE" | sed '/^[[:space:]]*$/d' > "/root/v380.env.clean.$TS"
install -m 600 -o root -g root "/root/v380.env.clean.$TS" "$FILE"
rm -f "/root/v380.env.clean.$TS"

echo "4. after (secret masked)"
sed 's/=.*/=XXX/' "$FILE" | cat -A | sed 's/^/   /'
stat -c '   mode %A %U:%G' "$FILE"

echo "5. sourcing test in a clean root shell"
if sh -c ". $FILE && [ -n \"\$V380_PASSWORD\" ]" 2>/dev/null; then
    echo "   source works and the variable is set"
    sh -c ". $FILE; printf '   password length: %s\n' \${#V380_PASSWORD}"
else
    echo "   still broken" >&2
    cp -p "/root/v380.env.bak.$TS" "$FILE"
    exit 1
fi

echo
echo "done. the decoder keeps running with its existing argv; no restart needed."
echo "rollback: sudo cp /root/v380.env.bak.$TS $FILE"

