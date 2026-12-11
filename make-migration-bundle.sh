#!/bin/sh
# make-migration-bundle.sh
#
# Collects everything needed to rebuild this node on antiX into one tarball.
#
#   sh  ~/make-migration-bundle.sh          # user-level (no root-only files)
#   sudo sh ~/make-migration-bundle.sh      # includes DB, units, go2rtc, nft
#
# Output: /home/axioo/migration/axioo-migration-<timestamp>.tar.gz  (mode 600)
set -u

TS=$(date +%Y%m%d-%H%M%S)
OUT=/home/axioo/migration
STAGE=$OUT/stage-$TS
BUNDLE=$OUT/axioo-migration-$TS.tar.gz
IS_ROOT=0
[ "$(id -u)" -eq 0 ] && IS_ROOT=1

mkdir -p "$OUT" "$STAGE"

echo "staging into $STAGE"

# --- always available -------------------------------------------------------
mkdir -p "$STAGE/objdet"
tar -C /home/axioo/objdet -cf - \
    --exclude=ncnn --exclude=tmp --exclude=__pycache__ \
    . 2>/dev/null | tar -C "$STAGE/objdet" -xf -

mkdir -p "$STAGE/v380decoder"
tar -C /home/axioo/v380decoder -cf - . 2>/dev/null | tar -C "$STAGE/v380decoder" -xf -

cp /home/axioo/objdet/v380.env "$STAGE/v380.env.user" 2>/dev/null || true
cp /etc/lightnvr/lightnvr.ini "$STAGE/lightnvr.ini" 2>/dev/null || true
cp /etc/fstab "$STAGE/fstab" 2>/dev/null || true
cp /home/axioo/.ssh/authorized_keys "$STAGE/authorized_keys" 2>/dev/null || true

# --- root-only ---------------------------------------------------------------
if [ "$IS_ROOT" -eq 1 ]; then
    mkdir -p "$STAGE/root"
    cp -p /etc/v380decoder/v380.env "$STAGE/root/v380.env" 2>/dev/null
    cp -p /etc/systemd/system/v380decoder.service "$STAGE/root/" 2>/dev/null
    cp -p /etc/systemd/system/detectd.service "$STAGE/root/" 2>/dev/null
    cp -p /etc/systemd/system/lightnvr-portguard.service "$STAGE/root/" 2>/dev/null
    cp -p /etc/nftables.d/lightnvr-portguard.nft "$STAGE/root/" 2>/dev/null
    cp -p /etc/lightnvr/go2rtc/go2rtc.yaml "$STAGE/root/" 2>/dev/null
    cp -p /var/lib/lightnvr/data/database/lightnvr.db "$STAGE/root/" 2>/dev/null
    /usr/sbin/nft list ruleset > "$STAGE/root/nft-ruleset.txt" 2>/dev/null
    systemctl cat lightnvr detectd v380decoder lightnvr-portguard \
        > "$STAGE/root/units.txt" 2>/dev/null
    echo "root-only files included"
else
    echo "running without sudo: DB, units, go2rtc.yaml and nft rules are NOT included"
fi

# --- manifest ----------------------------------------------------------------
{
  echo "created: $(date -Is)"
  echo "host: $(hostname)"
  echo "root bundle: $IS_ROOT"
  echo
  echo "included:"
  ( cd "$STAGE" && find . -type f | sed 's/^/  /' )
  echo
  echo "excluded:"
  echo "  recordings (29 GB), ncnn build tree (282 MB)"
} > "$STAGE/MANIFEST.txt"

tar -C "$STAGE" -czf "$BUNDLE" . 2>/dev/null
chown -R axioo:axioo "$OUT" 2>/dev/null || true
chmod 600 "$BUNDLE"

# keep secrets out of the clear
for f in "$STAGE/v380.env.user" "$STAGE/root/v380.env"; do
    [ -f "$f" ] && chmod 600 "$f"
done

echo
echo "bundle: $BUNDLE"
ls -lh "$BUNDLE" | awk '{print "  " $5}'
echo "staging dir kept at $STAGE (delete after checking the bundle)"

