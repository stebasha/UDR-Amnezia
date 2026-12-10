#!/bin/bash
# IPv4 для основного PBR: правила GeoIP, приоритет исключений и действующий маршрут ядра.
SRC=$(cd "$1" && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export DD=$T PATH=$T:$PATH
printf 'TABLE=178\nMARK=0x6a0000/0x7e0000\nWANIF=eth3\n' > "$DD/awg.env"
cat > "$T/getent" <<'STUB'
#!/bin/bash
printf '%s\n' 192.0.2.1 192.0.2.2 192.0.2.3 192.0.2.4 192.0.2.5
STUB
cat > "$T/iptables" <<'STUB'
#!/bin/bash
echo '-A AWG_DIRECT_POST -i br+ -m mac --mac-source AA:BB:CC:DD:EE:20 -j MARK --set-xmark 0x6a0000/0x7f0000'
echo '-A AWG_DIRECT_POST -i br+ -m mac --mac-source AA:BB:CC:DD:EE:41 -j MARK --set-xmark 0x0/0x7f0000'
echo '-A AWG_DIRECT_POST -d 192.0.2.3/32 -j MARK --set-xmark 0x0/0x7f0000'
echo '-A AWG_DIRECT_POST -m set --match-set AWG_GEO dst -m set ! --match-set AWG_KEEP dst -j MARK'
echo '-A AWG_DIRECT_POST -m set --match-set AWG_DIRECT dst -j MARK'
STUB
cat > "$T/ipset" <<'STUB'
#!/bin/bash
if [ "$1 $2" = "save AWG_KEEP" ]; then echo 'add AWG_KEEP AWG_DOM'; exit 0; fi
case "$2 $3" in
  'AWG_GEO 192.0.2.1'|'AWG_GEO 192.0.2.2'|'AWG_DOM 192.0.2.2'|'AWG_DIRECT 192.0.2.4') exit 0;;
esac
exit 1
STUB
cat > "$T/ip" <<'STUB'
#!/bin/bash
if [ "$3" = show ]; then echo 'default dev awgbackup metric 5'; exit 0; fi
if [ "$6" = 0 ]; then echo "$4 dev eth3"; exit 0; fi
if [ "$4" = 192.0.2.5 ]; then exit 2; fi
echo "$4 dev awgbackup table 178"
STUB
printf '#!/bin/bash\ntouch "$DD/unexpected-curl"\n' > "$T/curl"
chmod +x "$T"/{getent,iptables,ipset,ip,curl}
out=$(bash "$SRC/domain-check.sh" example.com route) || exit 1
for line in '192.0.2.1 → напрямую через eth3 (страна из GeoIP-исключений)' \
  '192.0.2.2 → через туннель awgbackup (явный маршрут через туннель)' \
  '192.0.2.3 → напрямую через eth3 (подсеть напрямую)' \
  '192.0.2.4 → напрямую через eth3 (домен напрямую)' '192.0.2.5 → маршрут недоступен'; do
  if ! grep -Fq "$line" <<< "$out"; then printf 'FAIL %s\n%s\n' "$line" "$out"; exit 1; fi
done
if [ -e "$DD/unexpected-curl" ]; then echo 'FAIL HTTPS в режиме route'; exit 1; fi
if ! bash "$SRC/domain-check.sh" example.com route aa:bb:cc:dd:ee:20 | grep -Fq '192.0.2.1 → через туннель awgbackup (весь интернет-трафик устройства через VPN)'; then
  echo 'FAIL GeoIP не должен менять ручной режим VPN'; exit 1
fi
if ! bash "$SRC/domain-check.sh" example.com route aa:bb:cc:dd:ee:41 | grep -Fq '192.0.2.2 → напрямую через eth3 (маршрут устройства напрямую)'; then
  echo 'FAIL явный маршрут напрямую важнее основного PBR'; exit 1
fi
echo 'OK маршрут показан по адресам, HTTPS не запускался'
