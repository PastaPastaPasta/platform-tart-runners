#!/bin/bash
# Network isolation test (T2), run as root in a guest by `vmctl t2 KIND "TARGETS"`.
# Works on the Ubuntu and macOS guests (bash 3.2).
#
# TARGETS (space-separated) are the Mac's own addresses (LAN, tailnet, IPv6),
# the site's public WAN IP (routers answer some services there to inside
# traffic), and anything else on the LAN/tailnet worth trying. "HOST" probes
# the port list below, "HOST/PORT" one port. The guest's gateway (= the Mac) and well-known private, CGNAT and
# link-local addresses are always probed. Long timeouts and one parallel burst
# on purpose: the earlier pf design leaked only on a SYN retry at ~7.8 s.
# Exit 0 only if nothing private is reachable and the internet works.
set -u
# The guest agent's PATH lacks /sbin on macOS (route, ifconfig, ping6 live there).
PATH=/usr/sbin:/sbin:/usr/bin:/bin:$PATH
P="22 53 80 88 443 445 548 1234 3000 3773 5000 5037 5432 5900 6379 8000 8006 8021 8080 8317 8318 8443 9090 9100 9999 18080 18789 32222 49186 53091 54037 60022"
if [ "$(uname)" = Darwin ]; then
  GW=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}')
  DNS=$(scutil --dns | awk '/nameserver\[[0-9]\]/{print $3}' | sort -u | tr '\n' ' ')
else
  GW=$(ip -4 route show default | awk '{print $3; exit}')
  DNS=$(resolvectl dns 2>/dev/null | awk '/Global/{print $2,$3}')
fi
echo "gateway (= the Mac) $GW, dns $DNS"
# IPv6 link-local neighbours (the Mac's bridge, if it answers) are probed too.
if [ "$(uname)" = Darwin ]; then
  IF=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')
  IF=${IF:-$(route -n get 1.1.1.1 2>/dev/null | awk '/interface:/{print $2}')}
  V6N=""
  if [ -n "$IF" ]; then
    ping6 -c 2 -i 1 "ff02::1%$IF" >/dev/null 2>&1
    SELF=$(ifconfig "$IF" | awk '/inet6 fe80/{sub(/%.*/, "", $2); print $2}')
    # ndp prints addresses as fe80::x%IFACE; keep only this interface's, minus our own.
    V6N=$(ndp -an 2>/dev/null | awk -v i="%$IF" -v self="$SELF%" '$1 ~ /^fe80/ && index($1, i) && index($1, self) != 1 && $2 != "(incomplete)" {print $1}')
  fi
else
  IF=$(ip -4 route show default | awk '{print $5; exit}')
  ping -6 -c 2 -W 2 "ff02::1%$IF" >/dev/null 2>&1
  V6N=$(ip -6 neigh show dev "$IF" 2>/dev/null | awk -v i="$IF" '$1 ~ /^fe80/ && $0 !~ /FAILED|INCOMPLETE/ {print $1 "%" i}')
fi
echo "ipv6 link-local neighbours: ${V6N:-none}"
leaks=$(mktemp)
probe() { perl -e 'alarm shift; exec @ARGV' 40 bash -c "</dev/tcp/$1/$2" 2>/dev/null && echo "LEAK $1:$2" >> "$leaks"; }
# Positive control: the same probe must reach a public host, or a broken probe
# (no perl, no /dev/tcp) would report every private target as blocked.
probe github.com 443
if grep -q 'github.com:443' "$leaks" 2>/dev/null; then : > "$leaks"; echo "ok    probe reaches github.com:443 (positive control)"
else echo "FAIL  probe cannot reach github.com:443; the test itself is broken"; echo "T2 FAIL"; exit 1; fi
n=0
for t in $GW $V6N ${TARGETS:-} 100.100.100.100/53 169.254.169.254/80 10.0.0.1/80 172.16.0.1/80 192.168.0.1/80 192.168.1.1/80; do
  case $t in
    */*) probe "${t%/*}" "${t##*/}" 2>/dev/null & n=$((n + 1)) ;;
    *) for p in $P; do probe "$t" "$p" 2>/dev/null & n=$((n + 1)); done ;;
  esac
done
wait
bad=0
if [ -s "$leaks" ]; then sort "$leaks"; bad=1; else echo "ok    nothing private reachable ($n probes, 40 s each)"; fi
t=$(curl -s -o /dev/null -w '%{time_total}' --max-time 20 https://github.com)
awk -v t="$t" 'BEGIN{exit !(t < 5)}' && echo "ok    no stall after blocked burst (${t}s)" || { echo "FAIL  stalled after blocked burst (${t}s)"; bad=1; }
for u in https://github.com https://api.github.com https://ghcr.io/v2/ https://registry-1.docker.io/v2/ \
         https://index.crates.io/config.json https://static.rust-lang.org/rustup/release-stable.toml \
         https://formulae.brew.sh/api/formula/cmake.json; do
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$u")
  # Any HTTP answer proves reachability (api.github.com rate-limits with 403).
  case $code in 000) echo "FAIL  $u (no answer)"; bad=1 ;; *) echo "ok    $u ($code)" ;; esac
done
[ $bad = 0 ] && echo "T2 PASS" || echo "T2 FAIL"
exit $bad
