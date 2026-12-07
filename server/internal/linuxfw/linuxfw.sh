#!/bin/bash
# EasyRMM Linux firewall management (ADR-0090), run by the EasyRMM agent as
# root. One script, one action per run:
#   status           detect the firewall backend and report it
#   rules            detect it and list its rules, chains and ufw profiles
#   rule_add         add one rule
#   rule_remove      remove one rule by the id `rules` reported
#   rule_replace     put a new rule in the place of one `rules` reported (id=, then r-*)
#   change_keep|change_revert|change_status   (op=ID) end or read a change this script armed
#   template_apply   mode=check reports which of a template's rules are
#                    present; mode=apply adds the missing ones, then checks;
#                    mode=preview lists the EasyRMM rules the template no longer
#                    holds and which of them must stay (changes nothing);
#                    mode=prune removes the listed ones (x-key=) with an
#                    automatic revert (revert-token=, revert-after=) unless
#                    the change is kept (change_keep)
#
# Arguments (never script text; the server validates them and this script
# checks them again): <action> then key=value words:
#   r-action=allow|deny|reject   r-dir=in|out   r-proto=tcp|udp|any
#   r-port=N|N-M   r-addr=ADDRESS|CIDR   r-zone=NAME (firewalld)
#   r-family=ipv4|ipv6   r-iface=NAME   r-service=NAME   r-icmp=TYPE   (r-proto may be icmp or icmpv6,
#   r-action may be limit on ufw)
#   r-comment=TEXT   id=ID (rule_remove, rule_replace)   mode=check|apply|preview|prune
#   op=ID window=SECONDS   (arm a change before anything is changed; see internal/linuxrevert)
#   t-rule=action|dir|proto|port|addr|zone|comment   (up to 64, template)
#   backend=NAME   (template_apply: refuse when the computer's differs)
#   x-key=KEY   (prune: a key preview listed)
#   srv=HOST:PORT   (where the agents connect; repeatable; no rule may block it)
#   time-limit=SECONDS   (accepted and ignored: the agent enforces it)
# The last line of output is EASYRMM-LINUXFW-RESULT-V1 and a JSON object.
#
# Works with bash 4.4 or later (Rocky 8, Debian 12, Ubuntu 22.04, Fedora).
# Nothing here is passed to eval; every value is validated, then quoted.

set -u
set -f
export LC_ALL=C
# EASYRMM_FW_PATH replaces the search path (the tests use it to stand in tools).
PATH="${EASYRMM_FW_PATH:-$PATH:/usr/sbin:/sbin}"
export PATH

PREFIX="EASYRMM-LINUXFW-RESULT-V1 "
# The module's own table. Until rc.15 it shared "inet easyrmm" with the hardening
# firewall step (ADR-0051), whose undo deleted it; nft_migrate moves what is left there.
NFT_TABLE="easyrmm_fw"
OLD_NFT_TABLE="easyrmm"
HARDENING_NFT_FILE="${EASYRMM_FW_HARDENING_FILE:-/etc/easyrmm-hardening/firewall.nft}"
UNIT_DIR="${EASYRMM_FW_UNIT_DIR:-/etc/systemd/system}"
FW_UNIT="easyrmm-fw-rules.service"
OLD_FW_UNIT="easyrmm-firewall.service"
NFT_FILE="${EASYRMM_FW_NFT_FILE:-/etc/easyrmm/firewall.nft}"
NO_PERSIST=0
MAX_RULES=2000

action="${1:-}"
[ $# -gt 0 ] && shift

# ---------------------------------------------------------------- JSON ----
jesc() { # jesc TEXT: TEXT as the inside of a JSON string
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\000-\037\177'
}
jstr() { printf '"%s"' "$(jesc "$1")"; }

RULES_JSON=""
CHAINS_JSON=""
PROFILES_JSON=""
ITEMS_JSON=""
EXTRAS_JSON=""
EXTRA_RULES_JSON=""
REVERT_SECONDS=0
PRUNED=0
NRULES=0

add_json() { # add_json VARNAME OBJECT: append to a comma-separated list
  local cur
  eval "cur=\${$1}"
  if [ -n "$cur" ]; then eval "$1=\"\$cur,\$2\""; else eval "$1=\"\$2\""; fi
}

BACKEND="none"
LAYER=""
ACTIVE="false"
AVAILABLE=""
VERSION=""
PERSISTENT="null"
NOTE=""
MODE=""
CODE=""
ZONES_JSON=""
SERVICES_JSON=""
IFACES_JSON=""
SSH_PORTS_JSON=""
CHANGE_JSON=""

emit() { # emit OK ERROR MESSAGE HAVE_RULES
  local out
  out="{\"action\":$(jstr "$action"),\"ok\":$1,\"error\":$(jstr "$2"),"
  [ -z "$CODE" ] || out="$out\"code\":$(jstr "$CODE"),"
  out="$out\"message\":$(jstr "$3"),"
  out="$out\"backend\":$(jstr "$BACKEND"),\"layer\":$(jstr "$LAYER"),\"active\":$ACTIVE,\"version\":$(jstr "$VERSION"),"
  out="$out\"available\":[$AVAILABLE],\"persistent\":$PERSISTENT,\"note\":$(jstr "$NOTE")"
  if [ "$4" = "yes" ]; then
    out="$out,\"rules\":[$RULES_JSON],\"chains\":[$CHAINS_JSON],\"appProfiles\":[$PROFILES_JSON]"
    out="$out,\"zones\":[$ZONES_JSON],\"services\":[$SERVICES_JSON],\"interfaces\":[$IFACES_JSON],\"sshPorts\":[$SSH_PORTS_JSON]"
  fi
  [ -z "$CHANGE_JSON" ] || out="$out,\"change\":$CHANGE_JSON"
  if [ "$action" = "template_apply" ] && [ "$MODE" != "" ]; then
    out="$out,\"template\":{\"mode\":$(jstr "$MODE"),\"items\":[$ITEMS_JSON],\"extras\":[$EXTRAS_JSON],\"extraRules\":[$EXTRA_RULES_JSON],\"revertSeconds\":$REVERT_SECONDS}"
  fi
  printf '%s%s}\n' "$PREFIX" "$out"
}

fail() { # fail MESSAGE: a refusal the console shows
  MODE=""
  emit false "$1" "" no
  exit 0
}

# refuse CODE MESSAGE: a refusal of the agent guard. The result carries the code, and the
# server fails the run with the message, so the console shows it.
refuse() {
  CODE="$1"
  fail "$2"
}

# --------------------------------------------------------- validation ----
have() { command -v "$1" >/dev/null 2>&1; }

valid_port() { # N or N-M, 1..65535
  local lo hi
  case "$1" in
    "" | *[!0-9-]*) return 1 ;;
    *-*-*) return 1 ;;
  esac
  lo="${1%%-*}"
  hi="${1##*-}"
  [ -n "$lo" ] && [ -n "$hi" ] || return 1
  [ "${#lo}" -le 5 ] && [ "${#hi}" -le 5 ] || return 1
  [ "$lo" -ge 1 ] && [ "$lo" -le 65535 ] && [ "$hi" -ge "$lo" ] && [ "$hi" -le 65535 ]
}
valid_addr() { # characters of an IPv4 or IPv6 address or CIDR (the server parses it)
  case "$1" in
    "") return 0 ;;
    *[!0-9a-fA-F:./]*) return 1 ;;
  esac
  [ "${#1}" -le 49 ]
}
valid_zone() { [ -z "$1" ] || printf '%s' "$1" | grep -Eq '^[a-z][a-z0-9_-]{0,31}$'; }
valid_iface() { [ -z "$1" ] || printf '%s' "$1" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.:@-]{0,14}$'; }
valid_service() { [ -z "$1" ] || printf '%s' "$1" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9 ._+-]{0,63}$'; }
valid_comment() { [ -z "$1" ] || printf '%s' "$1" | grep -Eq '^[A-Za-z0-9 ._:/-]{0,64}$'; }

addr_family() { case "$1" in *:*) echo 6 ;; *) echo 4 ;; esac; }

# ru_check validates the rule in R_* or fails with the reason.
ru_check() {
  case "$R_ACTION" in allow | deny | reject) ;; limit) [ "$BACKEND" = ufw ] || fail "Limit is a ufw action." ;; *) fail "Rule action must be allow, deny, reject or limit." ;; esac
  case "$R_DIR" in in | out) ;; *) fail "Rule direction must be in or out." ;; esac
  case "$R_PROTO" in tcp | udp | any | icmp | icmpv6) ;; *) fail "Rule protocol must be tcp, udp, any, icmp or icmpv6." ;; esac
  case "$R_FAMILY" in "" | ipv4 | ipv6) ;; *) fail "Rule family must be ipv4 or ipv6." ;; esac
  valid_addr "$R_ADDR" || fail "Rule address is not an IP address or range."
  valid_zone "$R_ZONE" || fail "Rule zone is not a valid zone name."
  valid_iface "$R_IFACE" || fail "Rule interface is not a valid interface name."
  valid_service "$R_SERVICE" || fail "Rule service is not a valid name."
  valid_comment "$R_COMMENT" || fail "Rule comment may hold letters, digits, spaces and . _ : / - only, at most 64."
  case "$R_ICMP" in "" | echo-request | echo-reply | destination-unreachable | time-exceeded | parameter-problem) ;; *) fail "Rule ICMP type is not one of the listed types." ;; esac
  [ -z "$R_ICMP" ] || case "$R_PROTO" in icmp | icmpv6) ;; *) fail "An ICMP type goes with the icmp or icmpv6 protocol." ;; esac
  [ -z "$R_IFACE" ] || [ "$BACKEND" != firewalld ] || fail "firewalld binds interfaces to zones; choose a zone instead."
  if [ -n "$R_SERVICE" ]; then
    [ "$R_PROTO" = any ] && [ -z "$R_PORT" ] && [ "$R_DIR" = in ] || fail "A service rule takes no protocol or port, and is for inbound traffic."
    case "$BACKEND" in ufw | firewalld) ;; *) fail "Services are for firewalld, and application profiles for ufw." ;; esac
    return 0
  fi
  case "$R_PROTO" in
    icmp | icmpv6)
      [ -z "$R_PORT" ] || fail "An ICMP rule takes no port."
      [ "$BACKEND" != ufw ] || fail "ufw rules here are for tcp, udp or any."
      [ "$BACKEND" != firewalld ] || [ -n "$R_ICMP" ] || fail "A firewalld ICMP rule names the ICMP type."
      ;;
    any)
      [ -z "$R_PORT" ] || fail "A rule for any protocol takes no port."
      [ -n "$R_ADDR" ] || [ -n "$R_IFACE" ] || fail "A rule for any protocol and any address would allow or block everything; give an address or an interface."
      ;;
    *) valid_port "$R_PORT" || fail "Enter a port from 1 to 65535, or a range such as 8000-8100." ;;
  esac
  if [ "$R_ACTION" = limit ]; then
    { [ "$R_DIR" = in ] && { [ "$R_PROTO" = tcp ] || [ "$R_PROTO" = udp ]; }; } || fail "Limit is for inbound tcp or udp rules."
  fi
}

# rule_key: a short stable name for the rule in R_*, used to tag the rules
# EasyRMM adds to nftables and iptables and to find them again.
rule_key() {
  # A rule with none of the newer fields is named as it always was, so the keys of rules added earlier still match.
  local extra=""
  if [ -n "$R_FAMILY$R_IFACE$R_SERVICE$R_ICMP" ]; then extra=" f=$R_FAMILY i=$R_IFACE v=$R_SERVICE t=$R_ICMP"; fi
  printf 'a=%s d=%s p=%s n=%s s=%s z=%s%s' "$R_ACTION" "$R_DIR" "$R_PROTO" "$R_PORT" "$R_ADDR" "$R_ZONE" "$extra" |
    sha256sum | cut -c1-12
}

# ---------------------------------------------------------- detection ----
detect() {
  local list="" v
  addb() { [ -n "$list" ] && list="$list,"; list="$list$(jstr "$1")"; }
  if have firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
    addb firewalld
    if [ "$BACKEND" = none ]; then
      BACKEND=firewalld ACTIVE=true
      VERSION="$(firewall-cmd --version 2>/dev/null | head -n1)"
    fi
  fi
  if have ufw && ufw status 2>/dev/null | head -n1 | grep -q '^Status: active'; then
    addb ufw
    if [ "$BACKEND" = none ]; then
      BACKEND=ufw ACTIVE=true
      VERSION="$(ufw version 2>/dev/null | head -n1)"
    fi
  fi
  if have nft && [ -n "$(nft list tables 2>/dev/null)" ]; then
    addb nftables
    if [ "$BACKEND" = none ]; then
      BACKEND=nftables ACTIVE=true
      VERSION="$(nft --version 2>/dev/null | head -n1)"
    fi
  fi
  if have iptables; then
    v="$(iptables --version 2>/dev/null | head -n1)"
    case "$v" in
      *nf_tables*) LAYER="iptables-nft" ;;
      *) LAYER="iptables-legacy" ;;
    esac
    # iptables-nft rules are nftables tables, reported through nftables;
    # legacy iptables is a backend when it holds rules or nothing else is.
    if [ "$LAYER" = iptables-legacy ] && [ "$(iptables -S 2>/dev/null | grep -c '^-A')" -gt 0 ]; then
      addb iptables
      if [ "$BACKEND" = none ]; then BACKEND=iptables ACTIVE=true VERSION="$v"; fi
    fi
  fi
  if [ "$BACKEND" = none ] && have nft; then
    addb nftables
    BACKEND=nftables ACTIVE=true
    VERSION="$(nft --version 2>/dev/null | head -n1)"
  fi
  if [ "$BACKEND" = none ] && have iptables; then
    addb iptables
    BACKEND=iptables ACTIVE=true VERSION="$v"
  fi
  AVAILABLE="$list"
  case "$BACKEND" in
    ufw | firewalld) LAYER="" ;;
    nftables) LAYER="nftables" ;;
    iptables) ;;
    *) LAYER="" ;;
  esac
}

# ssh_ports_found prints every port sshd listens on, or is set to listen on, one per line: the listening
# sockets (ss), the effective configuration (sshd -T) and a socket-activated ssh.socket. Nothing when none of
# them says: it never guesses.
ssh_ports_found() {
  local out=""
  if have ss; then
    out="$(ss -Hltnp 2>/dev/null | awk '/"sshd"/ { n = split($4, a, ":"); print a[n] }')"
  fi
  if have sshd; then
    # sshd -T fails without its privilege separation directory (a socket-activated sshd
    # may not have made it yet); sshd makes the same directory when it starts.
    [ -d "${EASYRMM_FW_SSHD_RUN:-/run/sshd}" ] || mkdir -p "${EASYRMM_FW_SSHD_RUN:-/run/sshd}" 2>/dev/null
    out="$out
$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }')"
  fi
  if have systemctl; then
    out="$out
$(systemctl show ssh.socket sshd.socket -p Listen 2>/dev/null | sed -n 's/^Listen=.*:\([0-9][0-9]*\) (Stream)$/\1/p')"
  fi
  out="$out
$(ssh_ports_configured)"
  printf '%s\n' "$out" | grep -E '^[0-9]{1,5}$' | sort -un
}

# ssh_ports_configured prints the ports the sshd configuration names: Port lines and the port of a ListenAddress
# (host:port, [v6]:port), in sshd_config and the files in sshd_config.d. A port found only here may not be listening
# yet; counting it is the careful choice.
ssh_ports_configured() {
  local dir="${EASYRMM_FW_SSHD_CONF:-/etc/ssh}" f
  local files=("$dir/sshd_config")
  set +f # this script runs without globbing; the drop-in files need it
  for f in "$dir"/sshd_config.d/*.conf; do [ -f "$f" ] && files+=("$f"); done
  set -f
  awk '
    FNR == 1 { inmatch = 0 }
    { sub(/#.*/, ""); k = tolower($1) }
    k == "match" { inmatch = 1 }
    inmatch { next }
    k == "port" && $2 ~ /^[0-9]+$/ { print $2 }
    k == "listenaddress" {
      if ($2 ~ /^\[.*\]:[0-9]+$/ || $2 ~ /^[^:]+:[0-9]+$/) { n = split($2, a, ":"); print a[n] }
    }
  ' "${files[@]}" 2>/dev/null
}

# ssh_ports is ssh_ports_found, or 22 when nothing says otherwise. Only the safety checks use it, where assuming
# the usual port is the careful choice; what the console shows comes from ssh_ports_found.
ssh_ports() {
  local out
  out="$(ssh_ports_found)"
  [ -n "$out" ] || out=22
  printf '%s\n' "$out"
}

# would_cut_ssh: a deny or reject of inbound traffic to an SSH port from
# anywhere. EasyRMM's agent connects outward; SSH is how people recover.
would_cut_ssh() {
  local sp lo hi
  case "$R_ACTION" in allow | limit) return 1 ;; esac
  # A deny of the ssh service (firewalld) or the OpenSSH profile (ufw) from everywhere.
  if [ "$R_DIR" = in ] && [ -z "$R_ADDR" ] && [ -n "$R_SERVICE" ]; then
    case "$R_SERVICE" in ssh | SSH | OpenSSH)
      SSH_HIT="$(ssh_ports | head -n 1)"
      return 0 ;;
    esac
  fi
  [ "$R_DIR" = in ] && [ "$R_PROTO" = tcp ] && [ -z "$R_ADDR" ] || return 1
  lo="${R_PORT%%-*}"
  hi="${R_PORT##*-}"
  for sp in $(ssh_ports); do
    if [ "$sp" -ge "$lo" ] && [ "$sp" -le "$hi" ]; then
      SSH_HIT="$sp"
      return 0
    fi
  done
  return 1
}

# ------------------------------------------------ edits that keep a rule's job ----
# NEEDED_VERB is what the refusal says is not allowed; REPLACING is 1 while a rule is being replaced, when a rule
# that something depends on may change as long as the new rule still does what the old one did.
NEEDED_VERB="removed"
REPLACING=0

# needed WHY MESSAGE: refuses (and exits) a change of a rule the agents or SSH depend on, unless this is a
# replacement that keeps what the rule did (needed_ok).
needed() {
  if [ "$REPLACING" = 1 ] && needed_ok "$1"; then return 0; fi
  refuse needed_rule "$2"
}

# addr_covers_all NET ADDRESS...: NET (any address when empty) holds every one of the addresses.
addr_covers_all() {
  local net="$1" a
  shift
  [ -n "$net" ] || return 0
  for a in "$@"; do addr_in "$net" "$a" || return 1; done
  return 0
}

# needed_ok WHY: the rule in R_* still does what the rule the guard named (WHY) did: it allows, and it allows the
# same port and the same peers. Loopback and established connections are never replaced.
needed_ok() {
  local why="$1" sp p
  [ "$R_ACTION" = allow ] || return 1
  case "$why" in
    *loopback* | *established*) return 1 ;;
    *"SSH ("*) # allows SSH (port N)
      sp="$(printf '%s' "$why" | sed -n 's/.*SSH (port \([0-9][0-9]*\)).*/\1/p')"
      [ -n "$sp" ] || return 1
      if [ -n "$R_SERVICE" ]; then
        case "$R_SERVICE" in ssh | SSH | OpenSSH) ;; *) return 1 ;; esac
      else
        { [ "$R_PROTO" = tcp ] || [ "$R_PROTO" = any ]; } && { [ "$R_PROTO" = any ] || port_in_range "$R_PORT" "$sp"; } || return 1
      fi
      # shellcheck disable=SC2046
      addr_covers_all "$R_ADDR" $(ssh_peers) ;;
    *"SSH session"*)
      # shellcheck disable=SC2046
      addr_covers_all "$R_ADDR" $(ssh_peers) ;;
    *"agents reach the server ("*)
      p="$(printf '%s' "$why" | sed -n 's/.*server (port \([0-9][0-9]*\)).*/\1/p')"
      if [ -n "$p" ]; then
        [ "$R_PROTO" = tcp ] && port_in_range "$R_PORT" "$p" || return 1
        # shellcheck disable=SC2046
        addr_covers_all "$R_ADDR" $(agent_addrs)
      else
        # shellcheck disable=SC2046
        addr_covers_all "$R_ADDR" $(agent_addrs)
      fi ;;
    *) return 1 ;;
  esac
}

# ------------------------------------------------------------ the agents ----
# Nothing this script does may stop the EasyRMM agent, the EasyPatch agent or MeshAgent from
# reaching the server: the agent is the only way to undo a change. The server says where
# they connect (srv=HOST:PORT); the computer adds what it sees: the peers the agents are
# connected to now, and its name servers.
SRV=()
SSH_HIT=""
AGENT_WHY=""

# live_peers: "ADDRESS PORT" of each connection the agents hold now.
live_peers() {
  have ss || return 0
  ss -Htnp state established 2>/dev/null | grep -E '"(easyrmm-agent|easypatch[^"]*|EasyPatch[^"]*|meshagent|MeshAgent)"' |
    awk '{ p = $4; n = match(p, /:[0-9]+$/); print substr(p, 1, n - 1) " " substr(p, n + 1) }' | sed -e 's/^\[//' -e 's/\]//'
}

# agent_ports: the ports the agents connect to (443 when nothing says).
agent_ports() {
  local s out
  out="$( {
    for s in ${SRV[@]+"${SRV[@]}"}; do printf '%s\n' "${s##*:}"; done
    live_peers | awk '{ print $2 }'
  } | grep -E '^[0-9]{1,5}$' | sort -un)"
  [ -n "$out" ] || out=443
  printf '%s\n' "$out"
}

# agent_addrs: the addresses of the server, as this computer sees them.
agent_addrs() {
  local s h
  for s in ${SRV[@]+"${SRV[@]}"}; do
    h="${s%:*}"
    h="${h#[}"
    h="${h%]}"
    if [ -z "$h" ]; then
      continue
    elif printf '%s' "$h" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$|^[0-9a-fA-F:]*:[0-9a-fA-F:]*$'; then
      printf '%s\n' "$h"
    elif have getent; then
      getent ahosts "$h" 2>/dev/null | awk '{ print $1 }'
    fi
  done
  live_peers | awk '{ print $1 }'
}

# resolvers: this computer's name servers.
resolvers() {
  awk '$1 == "nameserver" { print $2 }' "${EASYRMM_FW_RESOLV:-/etc/resolv.conf}" 2>/dev/null
  echo 127.0.0.53
}

bits_n() { # bits_n N WIDTH: N as WIDTH binary digits
  local n="$1" w="$2" i s=""
  for ((i = w - 1; i >= 0; i--)); do s="$s$(((n >> i) & 1))"; done
  printf '%s' "$s"
}

# ip_bits ADDRESS: its 32 (IPv4) or 128 (IPv6) bits as text, or a failure.
ip_bits() {
  local a="$1" g i fill s="" left right
  local l=() r=() o=()
  case "$a" in
    *:*)
      case "$a" in *::*) left="${a%%::*}" right="${a#*::}" fill=1 ;; *) left="$a" right="" fill=0 ;; esac
      IFS=: read -ra l <<<"$left"
      IFS=: read -ra r <<<"$right"
      if [ "$fill" = 1 ]; then fill=$((8 - ${#l[@]} - ${#r[@]})); else fill=0; fi
      [ "$fill" -ge 0 ] || return 1
      for g in ${l[@]+"${l[@]}"}; do s="$s$(bits_n "$((16#${g:-0}))" 16)"; done
      for ((i = 0; i < fill; i++)); do s="${s}0000000000000000"; done
      for g in ${r[@]+"${r[@]}"}; do s="$s$(bits_n "$((16#${g:-0}))" 16)"; done
      [ "${#s}" -eq 128 ] || return 1 ;;
    *.*)
      IFS=. read -ra o <<<"$a"
      [ "${#o[@]}" -eq 4 ] || return 1
      for g in "${o[@]}"; do
        case "$g" in "" | *[!0-9]*) return 1 ;; esac
        [ "$((10#$g))" -le 255 ] || return 1
        s="$s$(bits_n "$((10#$g))" 8)"
      done ;;
    *) return 1 ;;
  esac
  printf '%s' "$s"
}

# addr_in NET IP: IP is the address NET, or inside the range NET (CIDR).
addr_in() {
  local net="$1" ip="$2" len="" nb ib
  case "$net" in */*) len="${net#*/}" net="${net%/*}" ;; esac
  [ "$(addr_family "$net")" = "$(addr_family "$ip")" ] || return 1
  nb="$(ip_bits "$net")" || return 1
  ib="$(ip_bits "$ip")" || return 1
  case "$len" in "") len="${#nb}" ;; *[!0-9]*) return 1 ;; esac
  [ "$len" -le "${#nb}" ] || return 1
  [ "${nb:0:len}" = "${ib:0:len}" ]
}

# port_in_range SPEC PORT: PORT is in "N" or "N-M".
port_in_range() {
  local lo="${1%%-*}" hi="${1##*-}"
  [ "$2" -ge "$lo" ] && [ "$2" -le "$hi" ]
}

# range_overlap SPEC LO HI: "N" or "N-M" touches LO..HI.
range_overlap() {
  local lo="${1%%-*}" hi="${1##*-}"
  [ "$lo" -le "$3" ] && [ "$hi" -ge "$2" ]
}

# addr_hits_agent NET: NET (or any address when empty) holds one of the server's addresses.
addr_hits_agent() {
  local a
  [ -n "$1" ] || return 0
  for a in $(agent_addrs); do addr_in "$1" "$a" && return 0; done
  return 1
}

# would_cut_agent: the rule in R_* would block the agents' connection to the server (a deny
# or reject going out to it or to the name servers, or coming in where its replies arrive).
# It sets AGENT_WHY.
would_cut_agent() {
  case "$R_ACTION" in allow | limit) return 1 ;; esac
  local p ns lo hi
  # A rule for everything on an interface, with no address, cuts off whatever uses that interface: the agents.
  if [ "$R_PROTO" = any ] && [ -z "$R_ADDR" ] && [ -n "$R_IFACE" ] && [ "$R_IFACE" != lo ] && [ -z "$R_SERVICE" ]; then
    AGENT_WHY="it blocks everything on the network interface $R_IFACE, which the agents use to reach the server"
    return 0
  fi
  if [ "$R_DIR" = out ]; then
    if [ "$R_PROTO" = any ]; then
      { [ -n "$R_ADDR" ] && addr_hits_agent "$R_ADDR"; } || return 1
      AGENT_WHY="it blocks every connection to the server's address"
      return 0
    fi
    for p in $(agent_ports); do
      if [ "$R_PROTO" = tcp ] && port_in_range "$R_PORT" "$p" && addr_hits_agent "$R_ADDR"; then
        AGENT_WHY="it blocks outbound port $p, which the agents use to reach the server"
        return 0
      fi
    done
    if port_in_range "$R_PORT" 53; then
      if [ -z "$R_ADDR" ]; then
        AGENT_WHY="it blocks outbound port 53, which the agents need to find the server by name"
        return 0
      fi
      for ns in $(resolvers); do
        if addr_in "$R_ADDR" "$ns"; then
          AGENT_WHY="it blocks the name server $ns, which the agents need to find the server by name"
          return 0
        fi
      done
    fi
    return 1
  fi
  # Inbound: a new rule goes first in its chain, before the rule that lets replies in.
  if [ "$R_PROTO" = any ]; then
    { [ -n "$R_ADDR" ] && addr_hits_agent "$R_ADDR"; } || return 1
    AGENT_WHY="it blocks everything from the server's address, including the replies the agents wait for"
    return 0
  fi
  lo=32768 hi=60999
  if [ -r /proc/sys/net/ipv4/ip_local_port_range ]; then
    read -r lo hi </proc/sys/net/ipv4/ip_local_port_range 2>/dev/null || true
  fi
  case "$lo$hi" in "" | *[!0-9]*) lo=32768 hi=60999 ;; esac
  if range_overlap "$R_PORT" "$lo" "$hi" && addr_hits_agent "$R_ADDR"; then
    AGENT_WHY="it blocks inbound ports $lo-$hi, where the replies to the agents arrive"
    return 0
  fi
  return 1
}

# ------------------------------------------------------------ nftables ----
nft_ensure() {
  nft list table inet "$NFT_TABLE" >/dev/null 2>&1 && return 0
  nft add table inet "$NFT_TABLE" || return 1
  nft add chain inet "$NFT_TABLE" input '{ type filter hook input priority -10; policy accept; }' || return 1
  nft add chain inet "$NFT_TABLE" output '{ type filter hook output priority -10; policy accept; }' || return 1
}

# nft_persist saves only EasyRMM's own table and loads it at boot with a
# unit of ours; the administrator's configuration is not touched.
nft_persist() {
  [ "$NO_PERSIST" = 1 ] && return 0
  mkdir -p "$(dirname "$NFT_FILE")" || return 1
  {
    echo "# Written by EasyRMM (ADR-0090). Loaded by $FW_UNIT."
    echo "table inet $NFT_TABLE"
    echo "delete table inet $NFT_TABLE"
    nft list table inet "$NFT_TABLE"
  } >"$NFT_FILE.new" && mv "$NFT_FILE.new" "$NFT_FILE" || return 1
  chmod 600 "$NFT_FILE"
  if have systemctl && [ ! -f "$UNIT_DIR/$FW_UNIT" ]; then
    cat >"$UNIT_DIR/$FW_UNIT" <<EOF
[Unit]
Description=EasyRMM firewall rules
After=network-pre.target nftables.service
Before=network.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$(command -v nft) -f $NFT_FILE

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload >/dev/null 2>&1
    systemctl enable "$FW_UNIT" >/dev/null 2>&1
  fi
  PERSISTENT=true
}

# nft_migrate: a computer that ran rc.15 may hold this module's rules in the
# table the hardening step uses ("inet easyrmm"). They move to the module's own
# table (same order, same comments, so their keys still match), then leave the
# old one. The hardening rules there are not touched; the old table goes only
# when nothing is left in it and hardening has no rules file. If a step fails,
# the old rules stay where they are.
nft_migrate() {
  local old moves file chain h line
  have nft || return 0
  old="$(nft -a list table inet "$OLD_NFT_TABLE" 2>/dev/null)" || return 0
  moves="$(printf '%s\n' "$old" | awk '
    /^\tchain / { c = $2; next }
    c != "" && /^\t\t/ && /comment "easyrmm:[0-9a-f]+[ "]/ && match($0, / # handle [0-9]+$/) {
      line = substr($0, 1, RSTART - 1); sub(/^[ \t]+/, "", line)
      print c "\t" substr($0, RSTART + 10) "\t" line
    }')"
  [ -n "$moves" ] || return 0
  nft_ensure || return 1
  file="$NFT_FILE.migrate"
  mkdir -p "$(dirname "$file")" || return 1
  while IFS="$(printf '\t')" read -r chain h line; do
    case "$chain" in input | output) ;; *) continue ;; esac
    printf 'add rule inet %s %s %s\n' "$NFT_TABLE" "$chain" "$line"
  done <<EOT >"$file"
$moves
EOT
  if ! nft -f "$file" 2>/dev/null; then
    rm -f "$file"
    return 1
  fi
  rm -f "$file"
  while IFS="$(printf '\t')" read -r chain h line; do
    case "$chain$h" in "" | *[!A-Za-z0-9_.-]*) continue ;; esac
    nft delete rule inet "$OLD_NFT_TABLE" "$chain" handle "$h" 2>/dev/null
  done <<EOT
$moves
EOT
  if [ ! -f "$HARDENING_NFT_FILE" ] &&
    [ -z "$(nft list table inet "$OLD_NFT_TABLE" 2>/dev/null | awk '/^\t\t/ && !/^\t\ttype / { print }')" ]; then
    nft delete table inet "$OLD_NFT_TABLE" 2>/dev/null
  fi
  nft_persist 2>/dev/null || PERSISTENT=false
  # The unit that loaded the module's file under the hardening unit's name goes;
  # hardening's own unit (it loads its own file) stays.
  if [ -f "$UNIT_DIR/$OLD_FW_UNIT" ] && grep -qF "$NFT_FILE" "$UNIT_DIR/$OLD_FW_UNIT"; then
    if have systemctl; then systemctl disable "$OLD_FW_UNIT" >/dev/null 2>&1; fi
    rm -f "$UNIT_DIR/$OLD_FW_UNIT"
    if have systemctl; then systemctl daemon-reload >/dev/null 2>&1; fi
  fi
  return 0
}

# TAG_RULE says whether the rules this script writes carry EasyRMM's tag. Rules it adds do; a rule that someone
# else made and that is changed here stays theirs.
TAG_RULE=yes

# rule_comment: the comment of a rule this script writes, as the firewall stores it ("" for none).
rule_comment() {
  if [ "$TAG_RULE" = yes ]; then
    printf 'easyrmm:%s%s' "$(rule_key)" "${R_COMMENT:+ $R_COMMENT}"
  else
    printf '%s' "$R_COMMENT"
  fi
}

nft_expr() { # the rule expression for R_*
  local e="" which="saddr" fam=ip
  [ "$R_DIR" = out ] && which="daddr"
  if [ -n "$R_IFACE" ]; then
    if [ "$R_DIR" = out ]; then e="oifname \"$R_IFACE\" "; else e="iifname \"$R_IFACE\" "; fi
  fi
  if [ -n "$R_ADDR" ]; then
    [ "$(addr_family "$R_ADDR")" = 6 ] && fam=ip6
    e="$e$fam $which $R_ADDR "
  elif [ -n "$R_FAMILY" ]; then
    e="${e}meta nfproto $R_FAMILY "
  fi
  case "$R_PROTO" in
    tcp | udp) e="$e$R_PROTO dport $R_PORT " ;;
    icmp | icmpv6)
      if [ -n "$R_ICMP" ]; then
        e="$e$R_PROTO type $R_ICMP "
      elif [ "$R_PROTO" = icmp ]; then
        e="${e}ip protocol icmp "
      else
        e="${e}meta l4proto ipv6-icmp "
      fi ;;
  esac
  case "$R_ACTION" in allow) e="${e}accept" ;; deny) e="${e}drop" ;; reject) e="${e}reject" ;; esac
  echo "$e"
}

nft_has() {
  nft list table inet "$NFT_TABLE" 2>/dev/null | grep -Fq "easyrmm:$(rule_key)"
}

nft_add() {
  local expr chain err c
  nft_has && return 0
  nft_ensure || { NOTE="nft could not create the easyrmm table."; return 1; }
  chain=input
  [ "$R_DIR" = out ] && chain=output
  expr="$(nft_expr)"
  c="$(rule_comment)"
  # shellcheck disable=SC2086 # validated words, globbing is off
  err="$(nft insert rule inet "$NFT_TABLE" "$chain" $expr ${c:+comment "\"$c\""} 2>&1)" ||
    { NOTE="$(printf '%s' "$err" | head -c 300 | tr '\n' ' ')"; return 1; }
  nft_persist 2>/dev/null || PERSISTENT=false
}

# nft_live FAM TBL CHN HANDLE prints the rule that has the handle now, as nft_list shows it
# (no handle comment, trimmed), or fails when the chain has no such rule.
nft_live() {
  nft -a list chain "$1" "$2" "$3" 2>/dev/null | awk -v h="$4" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    /^\t\t/ {
      line = trim($0)
      if (match(line, /# handle [0-9]+$/) && substr(line, RSTART + 9) == h) { print trim(substr(line, 1, RSTART - 1)); found = 1; exit }
    }
    END { exit !found }'
}

# fingerprint TEXT: a short stable name of a rule's text.
fingerprint() {
  printf '%s' "$1" |
    sha256sum | cut -c1-12
}

# nft_closed FAM TBL CHN HANDLE: the chain drops what it does not accept (its policy is
# drop, or another rule drops or rejects), so removing an accept rule can cut traffic off.
nft_closed() {
  nft -a list chain "$1" "$2" "$3" 2>/dev/null | grep -v "# handle $4\$" |
    grep -Eq 'policy (drop|reject)|[[:space:]](drop|reject)([[:space:]]|$)'
}

# nft_guard ID: the checks before a removal; it refuses (and exits) when the rule changed
# since the list the operator saw, or when the agents' connection depends on it.
nft_guard() {
  local fam tbl chn h fp live why
  # shellcheck disable=SC2086
  set -- $1
  fam="${1:-}" tbl="${2:-}" chn="${3:-}" h="${4:-}" fp="${5:-}"
  case "$fam$tbl$chn" in "" | *[!A-Za-z0-9_.-]*) return 0 ;; esac
  case "$h" in "" | *[!0-9]*) return 0 ;; esac
  if [ -z "$fp" ]; then
    refuse rule_changed "That rule's id is from an old list, so EasyRMM cannot check that it is still the rule you saw. Read the rules again. Nothing was changed."
  fi
  live="$(nft_live "$fam" "$tbl" "$chn" "$h")" ||
    refuse rule_changed "That rule is not in the firewall any more, or the firewall changed. Read the rules again. Nothing was changed."
  [ "$(fingerprint "$live")" = "$fp" ] ||
    refuse rule_changed "The rule at that place is not the rule you saw: the firewall changed. Read the rules again. Nothing was changed."
  if nft_closed "$fam" "$tbl" "$chn" "$h"; then
    why="$(guard_reason "$live")"
    [ -z "$why" ] || needed "$why" "That rule cannot be $NEEDED_VERB: $why Without it this computer could lose its connection to EasyRMM. Nothing was changed."
  fi
}

nft_del() { # ID = "family table chain handle fingerprint"
  local fam tbl chn h fp
  # shellcheck disable=SC2086
  set -- $1
  [ $# -eq 5 ] || return 1
  fam="$1" tbl="$2" chn="$3" h="$4" fp="$5"
  case "$fam$tbl$chn" in *[!A-Za-z0-9_.-]*) return 1 ;; esac
  case "$h" in "" | *[!0-9]*) return 1 ;; esac
  case "$fp" in *[!0-9a-f]*) return 1 ;; esac
  # The handle must still be the rule that was listed: handles start again when a table is made again.
  [ "$(fingerprint "$(nft_live "$fam" "$tbl" "$chn" "$h")")" = "$fp" ] || return 1
  nft delete rule "$fam" "$tbl" "$chn" handle "$h" 2>/dev/null || return 1
  if [ "$tbl" = "$NFT_TABLE" ]; then nft_persist 2>/dev/null || PERSISTENT=false; fi
}

# nft_replace ID: the rule in R_* takes the place of the rule ID ("family table chain handle fingerprint"), in
# one nft command, so the chain is never without a rule there.
nft_replace() {
  local fam tbl chn h fp live expr err c
  # shellcheck disable=SC2086
  set -- $1
  [ $# -eq 5 ] || return 1
  fam="$1" tbl="$2" chn="$3" h="$4" fp="$5"
  case "$fam$tbl$chn" in *[!A-Za-z0-9_.-]*) return 1 ;; esac
  case "$h" in "" | *[!0-9]*) return 1 ;; esac
  case "$chn:$R_DIR" in input:in | output:out) ;; *) NOTE="A rule cannot move between the input and output chains; add a new rule and remove this one."; return 1 ;; esac
  live="$(nft_live "$fam" "$tbl" "$chn" "$h")" || return 1
  [ "$(fingerprint "$live")" = "$fp" ] || return 1
  case "$live" in *'comment "easyrmm:'*) TAG_RULE=yes ;; *) TAG_RULE=no ;; esac
  expr="$(nft_expr)"
  c="$(rule_comment)"
  # shellcheck disable=SC2086 # validated words, globbing is off
  err="$(nft replace rule "$fam" "$tbl" "$chn" handle "$h" $expr ${c:+comment "\"$c\""} 2>&1)" ||
    { NOTE="$(printf '%s' "$err" | head -c 300 | tr '\n' ' ')"; return 1; }
  if [ "$tbl" = "$NFT_TABLE" ]; then nft_persist 2>/dev/null || PERSISTENT=false; fi
}

nft_list() {
  nft -a list ruleset 2>/dev/null | awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    /^table / { fam=$2; tbl=$3; chain=""; next }
    /^\tchain / { chain=$2; next }
    chain != "" && /^\t\t/ {
      line=trim($0)
      if (line ~ /^type /) {
        policy=""
        if (match(line, /policy [a-z]+/)) policy=substr(line, RSTART+7, RLENGTH-7)
        printf "C\t%s\t%s\t%s\t%s\n", fam, tbl, chain, policy
        next
      }
      h=""
      if (match(line, /# handle [0-9]+$/)) { h=substr(line, RSTART+9); line=trim(substr(line, 1, RSTART-1)) }
      if (h != "") printf "R\t%s\t%s\t%s\t%s\t%s\n", fam, tbl, chain, h, line
      next
    }
    /^\t}/ { chain="" }
    /^}/ { chain="" }
  ' | head -n "$MAX_RULES" | while IFS="$(printf '\t')" read -r kind fam tbl chn a b; do
    if [ "$kind" = C ]; then
      printf 'C\t%s\n' "{\"name\":$(jstr "$chn"),\"table\":$(jstr "$fam $tbl"),\"policy\":$(jstr "$a")}"
    else
      printf 'R\t%s\n' "{\"id\":$(jstr "$fam $tbl $chn $a $(fingerprint "$b")"),\"section\":$(jstr "$fam $tbl $chn"),\"raw\":$(jstr "$b")}"
    fi
  done
}

# ------------------------------------------------------------ iptables ----
ipt_for() { # the binaries a rule applies to
  local bins=""
  case "$R_PROTO" in
    icmp) echo iptables; return ;;
    icmpv6) have ip6tables && echo ip6tables; return ;;
  esac
  if [ -n "$R_ADDR" ]; then
    if [ "$(addr_family "$R_ADDR")" = 4 ]; then bins="iptables"; else have ip6tables && bins="ip6tables"; fi
  else
    if [ "$R_FAMILY" != ipv6 ]; then bins="iptables"; fi
    if [ "$R_FAMILY" != ipv4 ]; then have ip6tables && bins="$bins ip6tables"; fi
  fi
  echo "$bins"
}

# ipt_comment: the comment of an iptables rule: the tag alone for a rule EasyRMM adds (as it always was), or the
# rule's own comment for a rule that was someone else's.
ipt_comment() {
  if [ "$TAG_RULE" = yes ]; then printf 'easyrmm:%s' "$(rule_key)"; else printf '%s' "$R_COMMENT"; fi
}

ipt_spec() { # the words of the rule after the chain, one per line
  if [ -n "$R_IFACE" ]; then
    if [ "$R_DIR" = out ]; then printf '%s\n' -o "$R_IFACE"; else printf '%s\n' -i "$R_IFACE"; fi
  fi
  case "$R_PROTO" in
    tcp | udp) printf '%s\n' -p "$R_PROTO" --dport "$(printf '%s' "$R_PORT" | tr - :)" ;;
    icmp) printf '%s\n' -p icmp; [ -z "$R_ICMP" ] || printf '%s\n' --icmp-type "$R_ICMP" ;;
    icmpv6) printf '%s\n' -p ipv6-icmp; [ -z "$R_ICMP" ] || printf '%s\n' --icmpv6-type "$R_ICMP" ;;
  esac
  if [ -n "$R_ADDR" ]; then
    if [ "$R_DIR" = out ]; then printf '%s\n' -d "$R_ADDR"; else printf '%s\n' -s "$R_ADDR"; fi
  fi
  if [ -n "$(ipt_comment)" ]; then printf '%s\n' -m comment --comment "$(ipt_comment)"; fi
  case "$R_ACTION" in allow) printf '%s\n' -j ACCEPT ;; deny) printf '%s\n' -j DROP ;; reject) printf '%s\n' -j REJECT ;; esac
}

ipt_run() { # ipt_run BIN VERB: BIN VERB CHAIN SPEC (insert goes first)
  local bin="$1" verb="$2" chain=INPUT args=()
  [ "$R_DIR" = out ] && chain=OUTPUT
  while IFS= read -r w; do args+=("$w"); done < <(ipt_spec)
  if [ "$verb" = -I ]; then "$bin" -w -I "$chain" 1 "${args[@]}"; else "$bin" -w "$verb" "$chain" "${args[@]}"; fi
}

ipt_has() {
  local bin
  for bin in $(ipt_for); do ipt_run "$bin" -C >/dev/null 2>&1 || return 1; done
  return 0
}

ipt_persist() {
  [ "$NO_PERSIST" = 1 ] && return 0
  local f4="" f6=""
  if [ -d /etc/iptables ] && have iptables-save; then
    f4=/etc/iptables/rules.v4 f6=/etc/iptables/rules.v6
  elif [ -f /etc/sysconfig/iptables ] && have iptables-save; then
    f4=/etc/sysconfig/iptables f6=/etc/sysconfig/ip6tables
  fi
  if [ -n "$f4" ] && iptables-save >"$f4" 2>/dev/null; then
    # The IPv6 rules go with them: a rule added to ip6tables is lost at reboot otherwise.
    if have ip6tables-save && { [ -f "$f6" ] || ip6tables-save 2>/dev/null | grep -q '^-A'; }; then
      ip6tables-save >"$f6" 2>/dev/null || { PERSISTENT=false; NOTE="The IPv6 rules could not be saved, so a reboot loses them."; return 0; }
    fi
    PERSISTENT=true
    return 0
  fi
  PERSISTENT=false
  NOTE="The rule is active now, but this computer has no iptables persistence (iptables-persistent or iptables-services), so a reboot loses it."
}

ipt_add() {
  local bin err
  ipt_has && return 0
  for bin in $(ipt_for); do
    ipt_run "$bin" -C >/dev/null 2>&1 && continue
    err="$(ipt_run "$bin" -I 2>&1)" || { NOTE="$(printf '%s' "$err" | head -c 300 | tr '\n' ' ')"; return 1; }
  done
  ipt_persist
}

ipt_del() { # ID = "v4|v6 CHAIN rule text after -A CHAIN"
  local fam chain text bin n
  fam="${1%% *}"
  chain="$(printf '%s' "$1" | cut -d' ' -f2)"
  text="$(printf '%s' "$1" | cut -d' ' -f3-)"
  case "$fam" in v4) bin=iptables ;; v6) bin=ip6tables ;; *) return 1 ;; esac
  case "$chain" in "" | *[!A-Za-z0-9_.-]*) return 1 ;; esac
  have "$bin" || return 1
  n="$("$bin" -S "$chain" 2>/dev/null | grep '^-A ' | awk -v want="-A $chain $text" '$0 == want { print NR; exit }')"
  [ -n "$n" ] || return 1
  "$bin" -w -D "$chain" "$n" 2>/dev/null || return 1
  ipt_persist
}

# ipt_replace ID: puts the rule in R_* in the place of the rule ID ("v4|v6 CHAIN text"), in one step.
ipt_replace() {
  local fam chain text bin n want newbin args=() w
  fam="${1%% *}"
  chain="$(printf '%s' "$1" | cut -d' ' -f2)"
  text="$(printf '%s' "$1" | cut -d' ' -f3-)"
  case "$fam" in v4) bin=iptables ;; v6) bin=ip6tables ;; *) return 1 ;; esac
  case "$chain" in INPUT | OUTPUT) ;; *) return 1 ;; esac
  have "$bin" || return 1
  case "$chain:$R_DIR" in INPUT:in | OUTPUT:out) ;; *) NOTE="A rule cannot move between the input and output chains; add a new rule and remove this one."; return 1 ;; esac
  newbin="$(ipt_for)"
  case " $newbin " in *" $bin "*) ;; *) NOTE="A rule cannot move between IPv4 and IPv6; add a new rule and remove this one."; return 1 ;; esac
  n="$("$bin" -S "$chain" 2>/dev/null | grep '^-A ' | awk -v want="-A $chain $text" '$0 == want { print NR; exit }')"
  [ -n "$n" ] || return 1
  # A rule EasyRMM added stays its own; a rule someone else made stays theirs, with its own comment.
  case "$text" in *'--comment "easyrmm:'* | *'--comment easyrmm:'*) TAG_RULE=yes ;; *) TAG_RULE=no ;; esac
  while IFS= read -r w; do args+=("$w"); done < <(ipt_spec)
  # The replacement goes in at the old rule's place, for this binary only.
  "$bin" -w -R "$chain" "$n" "${args[@]}" 2>/dev/null || return 1
  ipt_persist
}

# ipt_guard ID: refuses (and exits) a removal the agents' connection depends on.
ipt_guard() {
  local fam chain text bin dropping why
  fam="${1%% *}"
  chain="$(printf '%s' "$1" | cut -d' ' -f2)"
  text="$(printf '%s' "$1" | cut -d' ' -f3-)"
  case "$fam" in v4) bin=iptables ;; v6) bin=ip6tables ;; *) return 0 ;; esac
  case "$chain" in "" | *[!A-Za-z0-9_.-]*) return 0 ;; esac
  have "$bin" || return 0
  dropping="$("$bin" -S "$chain" 2>/dev/null | grep -v -x -F -e "-A $chain $text" | grep -Ec '^-P [A-Za-z0-9_.-]+ (DROP|REJECT)|-j (DROP|REJECT)')"
  [ "${dropping:-0}" -gt 0 ] || return 0
  why="$(guard_reason "-A $chain $text")"
  [ -z "$why" ] || needed "$why" "That rule cannot be $NEEDED_VERB: $why Without it this computer could lose its connection to EasyRMM. Nothing was changed."
}

ipt_list() {
  local bin fam
  for bin in iptables ip6tables; do
    have "$bin" || continue
    fam=v4
    [ "$bin" = ip6tables ] && fam=v6
    "$bin" -S 2>/dev/null | head -n "$MAX_RULES" | while IFS= read -r line; do
      # shellcheck disable=SC2086
      set -- $line
      case "$1" in
        -P) printf 'C\t%s\n' "{\"name\":$(jstr "$2"),\"table\":$(jstr "$fam filter"),\"policy\":$(jstr "${3:-}")}" ;;
        -A) printf 'R\t%s\n' "{\"id\":$(jstr "$fam $2 ${line#-A "$2" }"),\"section\":$(jstr "$fam filter $2"),\"raw\":$(jstr "${line#-A }")}" ;;
      esac
    done
  done
}

# ----------------------------------------------------------------- ufw ----
ufw_words() { # the words after "ufw" for R_*, one per line
  local fam=""
  printf '%s\n' "$R_ACTION" "$R_DIR"
  [ -z "$R_IFACE" ] || printf '%s\n' on "$R_IFACE"
  # A rule for one IP version, with no address, is written for the whole of that version.
  if [ -z "$R_ADDR" ]; then
    case "$R_FAMILY" in ipv4) fam=0.0.0.0/0 ;; ipv6) fam=::/0 ;; esac
  fi
  if [ -n "$R_SERVICE" ]; then
    if [ -n "$R_ADDR$fam" ]; then printf '%s\n' from "${R_ADDR:-$fam}" to any app "$R_SERVICE"; else printf '%s\n' "$R_SERVICE"; fi
  elif [ -n "$R_ADDR$fam$R_IFACE" ]; then
    if [ "$R_DIR" = out ]; then printf '%s\n' to "${R_ADDR:-${fam:-any}}"; else printf '%s\n' from "${R_ADDR:-${fam:-any}}" to any; fi
    if [ "$R_PROTO" != any ]; then printf '%s\n' port "$(printf '%s' "$R_PORT" | tr - :)" proto "$R_PROTO"; fi
  else
    printf '%s\n' "$(printf '%s' "$R_PORT" | tr - :)/$R_PROTO"
  fi
}

# ufw_has compares `ufw show added` with the rule, ignoring the default
# direction word and the comment.
ufw_has() {
  local want
  want="$(ufw_words | grep -vx in | tr '\n' ' ' | sed 's/ $//')"
  # "ufw show added" prints a rule's words as given, apart from the direction ufw adds itself.
  ufw show added 2>/dev/null | grep '^ufw ' | sed -e "s/ comment '.*'\$//" -e 's/^ufw //' | tr -s ' ' |
    awk -v want="$want" '{ gsub(/ in /, " "); gsub(/ in$/, ""); if ($0 == want) { found=1 } } END { exit !found }'
}

# ufw_replace ID: puts the rule in R_* in the place of the rule ID (a line of `ufw status numbered`): the new rule goes
# in at the old one's number, then the old rule (and its IPv6 twin) goes. The rule is there at every moment.
ufw_replace() {
  local args=() err n old
  ufw_has && { NOTE="A rule like that is already there."; return 1; }
  old="$(printf '%s' "$1" | tr -s ' ')"
  n="$(ufw status numbered 2>/dev/null | sed -n 's/^\[ *\([0-9][0-9]*\)\] *\(.*\)$/\1\t\2/p' |
    awk -F'\t' -v want="$old" '
      function norm(x) { gsub(/ *\(v6\)/, "", x); gsub(/ +/, " ", x); sub(/^ /, "", x); sub(/ $/, "", x); return x }
      { t=$2; gsub(/ +/, " ", t); sub(/ $/, "", t)
        if (t == want || (index(want, "(v6)") == 0 && norm(t) == want)) { print $1; exit } }')"
  [ -n "$n" ] || return 1
  while IFS= read -r w; do args+=("$w"); done < <(ufw_words)
  if [ -n "$R_COMMENT" ]; then args+=(comment "$R_COMMENT"); fi
  err="$(ufw insert "$n" "${args[@]}" 2>&1)" || { NOTE="$(printf '%s' "$err" | head -c 300 | tr '\n' ' ')"; return 1; }
  # The old rule moved down by the rules the insert made (one for IPv4, one more for IPv6 when both apply).
  ufw_del "$1" || { NOTE="The new rule is in, but the old one could not be removed."; return 1; }
  PERSISTENT=true
}

ufw_add() {
  local args=() err
  ufw_has && return 0
  while IFS= read -r w; do args+=("$w"); done < <(ufw_words)
  if [ -n "$R_COMMENT" ]; then args+=(comment "$R_COMMENT"); fi
  err="$(ufw "${args[@]}" 2>&1)" || { NOTE="$(printf '%s' "$err" | head -c 300 | tr '\n' ' ')"; return 1; }
  PERSISTENT=true
}

# ufw adds one rule for IPv4 and one for IPv6 ("(v6)") when both apply, so a
# rule of ours is up to two lines in `ufw status numbered`. A line's twin is the
# same text without its "(v6)" words. The list shows the pair as one rule (the
# IPv4 line's text is its id) and a removal deletes both.
ufw_del() { # ID = the rule's text as `ufw status numbered` shows it
  local n num rc=0
  # Highest number first: a delete renumbers the lines after it.
  n="$(ufw status numbered 2>/dev/null | sed -n 's/^\[ *\([0-9][0-9]*\)\] *\(.*\)$/\1\t\2/p' |
    awk -F'\t' -v want="$(printf '%s' "$1" | tr -s ' ')" '
      function norm(x) { gsub(/ *\(v6\)/, "", x); gsub(/ +/, " ", x); sub(/^ /, "", x); sub(/ $/, "", x); return x }
      { t=$2; gsub(/ +/, " ", t); sub(/ $/, "", t)
        if (t == want || (index(want, "(v6)") == 0 && norm(t) == want)) print $1 }' | sort -rn)"
  [ -n "$n" ] || return 1
  for num in $n; do
    ufw --force delete "$num" >/dev/null 2>&1 || rc=1
  done
  PERSISTENT=true
  return "$rc"
}

# ufw_guard ID: refuses (and exits) a removal the agents' connection or SSH depends on, when
# ufw's default for that direction is to deny.
ufw_guard() {
  local text="$1" def p sp why=""
  def="$(ufw status verbose 2>/dev/null | sed -n 's/^Default: \(.*\)$/\1/p' | head -n1)"
  case "$text" in
    *"ALLOW OUT"*)
      case "$def" in *"deny (outgoing)"* | *"reject (outgoing)"*) ;; *) return 0 ;; esac
      for p in $(agent_ports) 53; do
        case "$text" in *"$p/"* | "$p "* | *" $p "* | *" $p") why="It lets the EasyRMM agents reach the server (port $p)." ;; esac
      done
      case "$text" in
        "Anywhere "*"ALLOW OUT"*) why="It allows outbound traffic, which the EasyRMM agents need to reach the server." ;;
      esac ;;
    *"ALLOW"*)
      case "$def" in *"deny (incoming)"* | *"reject (incoming)"*) ;; *) return 0 ;; esac
      for sp in $(ssh_ports); do
        case "$text" in "$sp/"* | "$sp "* | "$sp") why="It allows SSH (port $sp)." ;; esac
      done
      case "$text" in OpenSSH*) why="It allows SSH." ;; esac ;;
  esac
  [ -z "$why" ] || needed "$why" "That rule cannot be $NEEDED_VERB: $why Without it this computer could lose its connection to EasyRMM or SSH. Nothing was changed."
}

ufw_list() {
  local t p d
  ufw status numbered 2>/dev/null | sed -n 's/^\[ *[0-9][0-9]*\] *\(.*\)$/\1/p' | tr -s ' ' | awk '
    function norm(x) { gsub(/ *\(v6\)/, "", x); gsub(/ +/, " ", x); sub(/^ /, "", x); sub(/ $/, "", x); return x }
    { t=$0; sub(/ $/, "", t); line[NR]=t; if (index(t, "(v6)") == 0) have[t]=1 }
    END { for (i = 1; i <= NR; i++) { if (index(line[i], "(v6)") > 0 && (norm(line[i]) in have)) continue; print line[i] } }
  ' | head -n "$MAX_RULES" | while IFS= read -r t; do
    printf 'R\t%s\n' "{\"id\":$(jstr "$t"),\"section\":\"ufw\",\"raw\":$(jstr "$t")}"
  done
  d="$(ufw status verbose 2>/dev/null | sed -n 's/^Default: \(.*\)$/\1/p' | head -n1)"
  [ -n "$d" ] && printf 'C\t%s\n' "{\"name\":\"default\",\"table\":\"ufw\",\"policy\":$(jstr "$d")}"
  ufw app list 2>/dev/null | sed -n 's/^   *\(.*[^ ]\) *$/\1/p' | head -n 200 | while IFS= read -r p; do
    printf 'P\t%s\n' "$(jstr "$p")"
  done
}

# ----------------------------------------------------------- firewalld ----
fwd_zone() {
  if [ -n "$R_ZONE" ]; then
    firewall-cmd --get-zones 2>/dev/null | tr ' ' '\n' | grep -qx "$R_ZONE" || return 1
    echo "$R_ZONE"
  else
    firewall-cmd --get-default-zone 2>/dev/null
  fi
}

fwd_kind() { # sets FWD_KIND (port, service or rich) and FWD_VALUE
  local fam="" src="" prt="" act
  if [ "$R_ACTION" = allow ] && [ -z "$R_ADDR" ] && [ -z "$R_FAMILY" ]; then
    if [ -n "$R_SERVICE" ]; then
      FWD_KIND=service
      FWD_VALUE="$R_SERVICE"
      return
    fi
    if [ "$R_PROTO" = tcp ] || [ "$R_PROTO" = udp ]; then
      FWD_KIND=port
      FWD_VALUE="$R_PORT/$R_PROTO"
      return
    fi
  fi
  FWD_KIND=rich
  if [ -n "$R_ADDR" ]; then
    if [ "$(addr_family "$R_ADDR")" = 6 ]; then fam='family="ipv6" '; else fam='family="ipv4" '; fi
    src="source address=\"$R_ADDR\" "
  elif [ -n "$R_FAMILY" ]; then
    fam="family=\"$R_FAMILY\" "
  fi
  case "$R_PROTO" in
    tcp | udp) prt="port port=\"$R_PORT\" protocol=\"$R_PROTO\" " ;;
    icmp) [ -n "$fam" ] || fam='family="ipv4" '; prt="icmp-type name=\"$R_ICMP\" " ;;
    icmpv6) [ -n "$fam" ] || fam='family="ipv6" '; prt="icmp-type name=\"$R_ICMP\" " ;;
  esac
  [ -z "$R_SERVICE" ] || prt="service name=\"$R_SERVICE\" "
  case "$R_ACTION" in allow) act=accept ;; deny) act=drop ;; reject) act=reject ;; esac
  FWD_VALUE="rule ${fam}${src}${prt}${act}"
}

fwd_has() {
  local z
  z="$(fwd_zone)" || return 1
  fwd_kind
  case "$FWD_KIND" in
    port) [ "$(firewall-cmd --zone="$z" --query-port="$FWD_VALUE" 2>/dev/null)" = yes ] ;;
    service) [ "$(firewall-cmd --zone="$z" --query-service="$FWD_VALUE" 2>/dev/null)" = yes ] ;;
    *) [ "$(firewall-cmd --zone="$z" --query-rich-rule="$FWD_VALUE" 2>/dev/null)" = yes ] ;;
  esac
}

fwd_add() {
  local z opt
  z="$(fwd_zone)" || { NOTE="That firewalld zone does not exist."; return 1; }
  fwd_has && return 0
  fwd_kind
  case "$FWD_KIND" in port) opt="--add-port" ;; service) opt="--add-service" ;; *) opt="--add-rich-rule" ;; esac
  firewall-cmd --permanent --zone="$z" "$opt=$FWD_VALUE" >/dev/null 2>&1 || return 1
  firewall-cmd --zone="$z" "$opt=$FWD_VALUE" >/dev/null 2>&1 || return 1
  PERSISTENT=true
}

fwd_del() { # ID = "zone|kind|value"
  local z k v opt
  z="${1%%|*}"
  k="$(printf '%s' "$1" | cut -d'|' -f2)"
  v="$(printf '%s' "$1" | cut -d'|' -f3-)"
  valid_zone "$z" || return 1
  [ -n "$z" ] && [ -n "$v" ] || return 1
  case "$k" in
    port) opt="--remove-port" ;;
    service) opt="--remove-service" ;;
    rich) opt="--remove-rich-rule" ;;
    *) return 1 ;;
  esac
  firewall-cmd --permanent --zone="$z" "$opt=$v" >/dev/null 2>&1 || return 1
  firewall-cmd --zone="$z" "$opt=$v" >/dev/null 2>&1 || return 1
  PERSISTENT=true
}

# fwd_layers ID: refuses (and exits) an edit of a rule that is in only one of firewalld's two layers, the running
# one and the saved one: changing it would change one and not the other.
fwd_layers() { # ID = "zone|kind|value"
  local z k v opt run saved
  z="${1%%|*}"
  k="$(printf '%s' "$1" | cut -d'|' -f2)"
  v="$(printf '%s' "$1" | cut -d'|' -f3-)"
  case "$k" in port) opt=port ;; service) opt=service ;; rich) opt=rich-rule ;; *) return 0 ;; esac
  run="$(firewall-cmd --zone="$z" "--query-$opt=$v" 2>/dev/null)"
  saved="$(firewall-cmd --permanent --zone="$z" "--query-$opt=$v" 2>/dev/null)"
  [ "$run" = "$saved" ] ||
    refuse runtime_differs "That rule is in the running firewall ($run) and in the saved one ($saved), not in both. Reload firewalld or save the running rules first. Nothing was changed."
}

# fwd_replace ID: adds the rule in R_* and then removes the rule ID. Both layers; the new rule is there first.
fwd_replace() {
  local z old
  old="$1"
  z="$(fwd_zone)" || { NOTE="That firewalld zone does not exist."; return 1; }
  fwd_kind
  # The same rule in the same zone: nothing to do.
  [ "$old" = "$z|$FWD_KIND|$FWD_VALUE" ] && return 0
  fwd_add || return 1
  fwd_del "$old" || { NOTE="The new rule is in, but the old one could not be removed."; return 1; }
}

# fwd_guard ID: refuses (and exits) removing the SSH service or port from a zone that rejects
# the rest.
fwd_guard() { # ID = "zone|kind|value"
  local z k v sp why=""
  z="${1%%|*}"
  k="$(printf '%s' "$1" | cut -d'|' -f2)"
  v="$(printf '%s' "$1" | cut -d'|' -f3-)"
  valid_zone "$z" || return 0
  case "$(firewall-cmd --zone="$z" --get-target 2>/dev/null)" in ACCEPT) return 0 ;; esac
  case "$k:$v" in service:ssh) why="It allows SSH." ;; esac
  for sp in $(ssh_ports); do
    case "$k:$v" in "port:$sp/tcp") why="It allows SSH (port $sp)." ;; esac
    case "$k:$v" in "rich:"*"port=\"$sp\""*accept*) why="It allows SSH (port $sp)." ;; esac
  done
  [ -z "$why" ] || needed "$why" "That rule cannot be $NEEDED_VERB: $why Without it this computer could lose its way in. Nothing was changed."
}

fwd_list() {
  local z item
  for z in $(firewall-cmd --get-active-zones 2>/dev/null | grep -v '^ ' | head -n 20); do
    firewall-cmd --zone="$z" --list-ports 2>/dev/null | tr ' ' '\n' | grep -v '^$' | while IFS= read -r item; do
      printf 'R\t%s\n' "{\"id\":$(jstr "$z|port|$item"),\"section\":$(jstr "zone $z"),\"raw\":$(jstr "port $item")}"
    done
    firewall-cmd --zone="$z" --list-services 2>/dev/null | tr ' ' '\n' | grep -v '^$' | while IFS= read -r item; do
      printf 'R\t%s\n' "{\"id\":$(jstr "$z|service|$item"),\"section\":$(jstr "zone $z"),\"raw\":$(jstr "service $item")}"
    done
    firewall-cmd --zone="$z" --list-rich-rules 2>/dev/null | grep -v '^$' | while IFS= read -r item; do
      printf 'R\t%s\n' "{\"id\":$(jstr "$z|rich|$item"),\"section\":$(jstr "zone $z"),\"raw\":$(jstr "$item")}"
    done
    printf 'C\t%s\n' "{\"name\":$(jstr "$z"),\"table\":\"firewalld\",\"policy\":$(jstr "$(firewall-cmd --zone="$z" --get-target 2>/dev/null)")}"
  done
}

# ------------------------------------------------------------ dispatch ----
backend_do() { # backend_do VERB [ARG]
  case "$BACKEND:$1" in
    nftables:replace) nft_replace "$2" ;; iptables:replace) ipt_replace "$2" ;; ufw:replace) ufw_replace "$2" ;; firewalld:replace) fwd_replace "$2" ;;
    nftables:has) nft_has ;; nftables:add) nft_add ;; nftables:del) nft_del "$2" ;; nftables:list) nft_list ;; nftables:guard) nft_guard "$2" ;;
    iptables:has) ipt_has ;; iptables:add) ipt_add ;; iptables:del) ipt_del "$2" ;; iptables:list) ipt_list ;; iptables:guard) ipt_guard "$2" ;;
    ufw:has) ufw_has ;; ufw:add) ufw_add ;; ufw:del) ufw_del "$2" ;; ufw:list) ufw_list ;; ufw:guard) ufw_guard "$2" ;;
    firewalld:has) fwd_has ;; firewalld:add) fwd_add ;; firewalld:del) fwd_del "$2" ;; firewalld:list) fwd_list ;; firewalld:guard) fwd_guard "$2" ;;
    *) return 1 ;;
  esac
}

# list_choices fills what the rule form's drop-downs offer: this computer's network interfaces, its sshd ports, and the
# zones and services of firewalld (the application profiles of ufw are the services there).
list_choices() {
  local name st addrs a z def act s
  ZONES_JSON="" SERVICES_JSON="" IFACES_JSON="" SSH_PORTS_JSON=""
  # The ports sshd really uses, for the library's SSH entry: none when the computer has no sshd.
  for s in $(ssh_ports_found); do add_json SSH_PORTS_JSON "$(jstr "$s")"; done
  if have ip; then
    while IFS="$(printf '\t')" read -r name st; do
      printf '%s' "$name" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.:@-]{0,14}$' || continue
      addrs=""
      for a in $(ip -o addr show dev "$name" 2>/dev/null | awk '{ print $4 }' | head -n 8); do
        [ -n "$addrs" ] && addrs="$addrs,"
        addrs="$addrs$(jstr "$a")"
      done
      add_json IFACES_JSON "{\"name\":$(jstr "$name"),\"state\":$(jstr "$st"),\"addresses\":[$addrs]}"
    done < <(ip -o link show 2>/dev/null | head -n 200 | awk '{ n = $2; sub(/:$/, "", n); sub(/@.*/, "", n); st = "unknown"; if (match($0, / state [A-Z]+/)) st = tolower(substr($0, RSTART + 7, RLENGTH - 7)); printf "%s\t%s\n", n, st }')
  fi
  if [ "$BACKEND" = firewalld ]; then
    def="$(firewall-cmd --get-default-zone 2>/dev/null)"
    act="$(firewall-cmd --get-active-zones 2>/dev/null | grep -v '^ ')"
    for z in $(firewall-cmd --get-zones 2>/dev/null | head -n 100); do
      valid_zone "$z" || continue
      a=false s=false
      # The default zone holds every interface no other zone claims, so it is in use even when it is not listed.
      [ "$z" = "$def" ] && s=true a=true
      printf '%s\n' "$act" | grep -qx "$z" && a=true
      add_json ZONES_JSON "{\"name\":$(jstr "$z"),\"default\":$s,\"active\":$a}"
    done
    for s in $(firewall-cmd --get-services 2>/dev/null | tr ' ' '\n' | head -n 1000); do
      valid_service "$s" || continue
      add_json SERVICES_JSON "$(jstr "$s")"
    done
  elif [ "$BACKEND" = ufw ]; then
    while IFS= read -r s; do
      valid_service "$s" || continue
      add_json SERVICES_JSON "$(jstr "$s")"
    done < <(ufw app list 2>/dev/null | sed -n 's/^   *\(.*[^ ]\) *$/\1/p' | head -n 200)
  fi
}

load_rules() {
  local kind rest
  RULES_JSON="" CHAINS_JSON="" PROFILES_JSON="" NRULES=0
  while IFS="$(printf '\t')" read -r kind rest; do
    case "$kind" in
      R) add_json RULES_JSON "$rest"; NRULES=$((NRULES + 1)) ;;
      C) add_json CHAINS_JSON "$rest" ;;
      P) add_json PROFILES_JSON "$rest" ;;
    esac
  done < <(backend_do list)
  list_choices
}

check_supported() {
  case "$BACKEND" in
    nftables | iptables | ufw | firewalld) ;;
    *) fail "No supported firewall was found on this computer (nftables, iptables, ufw or firewalld)." ;;
  esac
  [ "$ACTIVE" = true ] || fail "The $BACKEND firewall is installed but not active; EasyRMM does not turn a firewall on."
}

check_rule_for_backend() {
  if [ "$BACKEND" = firewalld ] && [ "$R_DIR" = out ]; then
    fail "Outbound rules are not supported on firewalld."
  fi
}

read_args() {
  R_ACTION="" R_DIR=in R_PROTO="" R_PORT="" R_ADDR="" R_ZONE="" R_COMMENT="" R_FAMILY="" R_IFACE="" R_SERVICE="" R_ICMP=""
  RULE_ID="" WANT_BACKEND="" OP="" WINDOW=0
  TEMPLATE=()
  PRUNE_KEYS=()
  local w
  for w in "$@"; do
    case "$w" in
      r-action=*) R_ACTION="${w#r-action=}" ;;
      r-dir=*) R_DIR="${w#r-dir=}" ;;
      r-proto=*) R_PROTO="${w#r-proto=}" ;;
      r-port=*) R_PORT="${w#r-port=}" ;;
      r-addr=*) R_ADDR="${w#r-addr=}" ;;
      r-zone=*) R_ZONE="${w#r-zone=}" ;;
      r-comment=*) R_COMMENT="${w#r-comment=}" ;;
      r-family=*) R_FAMILY="${w#r-family=}" ;;
      r-iface=*) R_IFACE="${w#r-iface=}" ;;
      r-service=*) R_SERVICE="${w#r-service=}" ;;
      r-icmp=*) R_ICMP="${w#r-icmp=}" ;;
      id=*) RULE_ID="${w#id=}" ;;
      op=*) OP="${w#op=}" ;;
      window=*) WINDOW="${w#window=}" ;;
      mode=*) MODE="${w#mode=}" ;;
      backend=*) WANT_BACKEND="${w#backend=}" ;;
      t-rule=*) TEMPLATE+=("${w#t-rule=}") ;;
      x-key=*) PRUNE_KEYS+=("${w#x-key=}") ;;
      srv=*) printf '%s' "${w#srv=}" | grep -Eq '^[][A-Za-z0-9._:-]{1,255}$' && SRV+=("${w#srv=}") ;;
      time-limit=*) ;;
      *) policy_arg "$w" || fail "Unknown argument." ;;
    esac
  done
  case "$WINDOW" in "" | *[!0-9]*) fail "The window must be a number of seconds." ;; esac
  if [ -n "$OP" ]; then printf '%s' "$OP" | grep -Eq '^[0-9a-fA-F-]{8,64}$' || fail "The operation ID is not valid."; fi
}

# extra_raw KEY: the rules that carry an EasyRMM key, one per line, as the firewall prints them.
extra_raw() {
  {
    have nft && nft list table inet "$NFT_TABLE" 2>/dev/null
    have iptables && iptables -S 2>/dev/null
    have ip6tables && ip6tables -S 2>/dev/null
  } | grep -F "easyrmm:$1" | sed -e 's/^[[:space:]]*//' -e 's/ # handle [0-9]*$//'
}

# ssh_peers: the addresses of the SSH sessions open now.
ssh_peers() {
  have ss || return 0
  local sp
  for sp in $(ssh_ports); do
    ss -Htn state established "( sport = :$sp )" 2>/dev/null | awk '{print $NF}'
  done | sed -e 's/:[0-9]*$//' -e 's/^\[//' -e 's/\]$//' | sort -u
}

# guard_reason RAW prints why a rule must never be removed, or nothing: loopback,
# established connections, SSH (every port sshd uses), the address of a current SSH
# session, and what lets the EasyRMM agents reach the server (its port, its address, name
# lookups).
guard_reason() {
  local raw="$1" sp peer p a
  case "$raw" in
    *'iifname "lo"'* | *'oifname "lo"'* | *' -i lo '* | *' -o lo '* | *' -i lo' | *' -o lo')
      echo "It allows loopback traffic."
      return ;;
  esac
  case "$raw" in
    *"ct state"*established* | *"ct state"*related* | *ESTABLISHED* | *RELATED*)
      echo "It allows established connections."
      return ;;
  esac
  for sp in $(ssh_ports); do
    case "$raw" in
      *"dport $sp "*accept* | *"dport $sp "*ACCEPT* | *"dport $sp" | *"dport {"*[\ ,]"$sp"[,\ ]*accept* | *"--dport $sp"*ACCEPT*)
        echo "It allows SSH (port $sp)."
        return ;;
    esac
  done
  case "$raw" in
    *accept* | *ACCEPT*)
      for p in $(agent_ports) 53; do
        case "$raw" in
          *"dport $p "* | *"dport $p" | *"dport {"*[\ ,]"$p"[,\ ]*)
            echo "It lets the EasyRMM agents reach the server (port $p)."
            return ;;
        esac
      done
      for a in $(agent_addrs); do
        case "$raw" in *"$a"*)
          echo "It lets the EasyRMM agents reach the server ($a)."
          return ;;
        esac
      done ;;
  esac
  while IFS= read -r peer; do
    [ -n "$peer" ] || continue
    case "$raw" in *"$peer"*)
      echo "It matches the address of a current SSH session ($peer)."
      return ;;
    esac
  done < <(ssh_peers)
}

# key_reason KEY: the reason any rule with this key must stay, or nothing.
key_reason() {
  local line r
  while IFS= read -r line; do
    r="$(guard_reason "$line")"
    if [ -n "$r" ]; then echo "$r"; return; fi
  done < <(extra_raw "$1")
}

# list_extras sets EXTRA_KEYS: the tagged keys the template does not hold ($keys).
list_extras() {
  EXTRA_KEYS=()
  local k
  while IFS= read -r k; do
    case "$keys" in *"|$k|"*) ;; *) EXTRA_KEYS+=("$k") ;; esac
  done < <( (
    have nft && nft list table inet "$NFT_TABLE" 2>/dev/null
    have iptables && iptables -S 2>/dev/null
    have ip6tables && ip6tables -S 2>/dev/null
  ) | grep -o 'easyrmm:[0-9a-f]\{12\}' | sort -u | sed 's/^easyrmm://')
}

# describe_extras fills EXTRA_RULES_JSON: each extra with its rule text and, when it must stay, why.
describe_extras() {
  local k raw why
  EXTRA_RULES_JSON=""
  for k in "${EXTRA_KEYS[@]}"; do
    raw="$(extra_raw "$k" | head -n 3 | tr '\n' ';' | head -c 300)"
    why="$(key_reason "$k")"
    add_json EXTRA_RULES_JSON "{\"key\":$(jstr "$k"),\"raw\":$(jstr "$raw"),\"kept\":$(jstr "$why")}"
  done
}

# remove_key KEY removes every rule that carries the key; PRUNED counts them.
remove_key() {
  local k="$1" line chain h bin fam
  if have nft; then
    while read -r chain h; do
      case "$chain$h" in "" | *[!A-Za-z0-9_.-]*) continue ;; esac
      nft delete rule inet "$NFT_TABLE" "$chain" handle "$h" 2>/dev/null && PRUNED=$((PRUNED + 1))
    done < <(nft -a list table inet "$NFT_TABLE" 2>/dev/null | awk -v k="easyrmm:$k" '
      /^\tchain / { c = $2 }
      index($0, k) && match($0, /# handle [0-9]+$/) { print c, substr($0, RSTART + 9) }')
  fi
  for bin in iptables ip6tables; do
    have "$bin" || continue
    fam=v4
    [ "$bin" = ip6tables ] && fam=v6
    while IFS= read -r line; do
      # shellcheck disable=SC2086
      set -- $line
      if [ -n "$OP" ] && type rv_record >/dev/null 2>&1; then
        rv_record "$OP" prune.ipt "$bin$(printf '\t')filter$(printf '\t')$2$(printf '\t')${line#-A "$2" }"
      fi
      ipt_del "$fam $2 ${line#-A "$2" }" && PRUNED=$((PRUNED + 1))
    done < <("$bin" -S 2>/dev/null | grep -F "easyrmm:$k" | grep '^-A ')
  done
}

set_rule_from_template() { # "action|dir|proto|port|addr|zone|comment[|family|iface|service|icmp]"
  local IFS='|'
  # shellcheck disable=SC2086
  set -- $1
  R_ACTION="${1:-}" R_DIR="${2:-}" R_PROTO="${3:-}" R_PORT="${4:-}" R_ADDR="${5:-}" R_ZONE="${6:-}" R_COMMENT="${7:-}"
  R_FAMILY="${8:-}" R_IFACE="${9:-}" R_SERVICE="${10:-}" R_ICMP="${11:-}"
}

# ------------------------------------------------------- keep or revert ----
# A change that something could cut off is armed on this computer before anything is changed (internal/linuxrevert):
# the saved state and a systemd timer are in place, and the timer puts everything back at the deadline unless the
# change is kept. The library is there for every real run (the server sends it with this script).
MODULE=linux_firewall_rule
ARMED=0
ARM_DEADLINE=""

have_rv() { type rv_arm >/dev/null 2>&1; }

# busy_check refuses (and exits) a write while another change is open on this computer.
busy_check() {
  local cur
  type rv_busy >/dev/null 2>&1 || return 0
  if cur="$(rv_busy)"; then
    refuse revert_pending "This computer has a change ($cur) that is not kept yet. Keep it or revert it first. Nothing was changed."
  fi
}

# change_json STATE DEADLINE_EPOCH [DETAIL] sets the change the result reports.
change_json() {
  local dl=""
  case "${2:-}" in "" | *[!0-9]*) ;; *) dl="$(date -u -d "@$2" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)" ;; esac
  CHANGE_JSON="{\"opId\":$(jstr "$OP"),\"state\":$(jstr "$1"),\"deadline\":$(jstr "$dl"),\"detail\":$(jstr "${3:-}")}"
}

# arm_change KIND [FILE...] arms the change named by op= (nothing without one). It refuses (and exits) when the
# computer cannot put the change back by itself; nothing has changed then.
arm_change() {
  local out rc line code detail
  [ -n "$OP" ] || return 0
  { have_rv && [ "$WINDOW" -ge 20 ] && [ "$WINDOW" -le 3600 ]; } ||
    refuse revert_unavailable "This computer cannot put the change back by itself (no revert library, or no window), so nothing was changed."
  out="$(rv_arm "$OP" "$MODULE" "$WINDOW" "$@")"
  rc=$?
  line="$(printf '%s\n' "$out" | sed -n 's/^RV_RESULT //p' | tail -n 1)"
  code="${line%% *}"
  detail="${line#"$code"}"
  detail="${detail# }"
  if [ "$rc" -ne 0 ] || [ "$code" != armed ]; then
    case "$code" in
      revert_pending) refuse revert_pending "This computer has a change ($detail) that is not kept yet. Keep it or revert it first. Nothing was changed." ;;
      *) refuse revert_unavailable "This computer cannot put the change back by itself ($detail), so nothing was changed." ;;
    esac
  fi
  ARMED=1
  ARM_DEADLINE="${detail##* }"
  # Nothing is made permanent until the change is kept.
  NO_PERSIST=1
}

# abandon_change: the change did not happen; the armed revert is run at once, so nothing is left armed.
abandon_change() {
  [ "$ARMED" = 1 ] || return 0
  rv_revert_now "$OP" >/dev/null 2>&1
  ARMED=0
  change_json reverted "" "The change did not happen."
}

# change_files ID: the files a change of the rule ID has to save (nftables and iptables rules live in the kernel).
change_files() {
  case "$BACKEND" in
    ufw) echo /etc/ufw/user.rules /etc/ufw/user6.rules ;;
    firewalld)
      local z="${1%%|*}"
      valid_zone "$z" && [ -n "$z" ] && echo "/etc/firewalld/zones/$z.xml" ;;
  esac
}

SNAP_POS=""
# snapshot_rule OPERATION ID: records, in the change, what puts the rule ID back: the rule's text and its place.
snapshot_rule() {
  local opn="$1" id="$2" fam tbl chn h fp bin chain text n
  [ "$ARMED" = 1 ] || return 0
  rv_put "$OP" rule.op "$opn"
  case "$BACKEND" in
    nftables)
      # shellcheck disable=SC2086
      set -- $id
      fam="$1" tbl="$2" chn="$3" h="$4"
      rv_put "$OP" rule.engine nft
      rv_put "$OP" rule.fam "$fam"
      rv_put "$OP" rule.table "$tbl"
      rv_put "$OP" rule.chain "$chn"
      rv_put "$OP" rule.saved "$(nft_live "$fam" "$tbl" "$chn" "$h")"
      rv_put "$OP" rule.prev "$(nft -a list chain "$fam" "$tbl" "$chn" 2>/dev/null | awk -v h="$h" '
        { line = $0; sub(/^[ \t]+/, "", line)
          if (line ~ /^(table|chain) /) next
          if (match(line, / # handle [0-9]+$/)) {
            if (substr(line, RSTART + 10) == h) { print prev; exit }
            prev = substr(line, 1, RSTART - 1) } }')"
      SNAP_POS="$fam $tbl $chn $h"
      ;;
    iptables)
      fam="${id%% *}"
      chain="$(printf '%s' "$id" | cut -d' ' -f2)"
      text="$(printf '%s' "$id" | cut -d' ' -f3-)"
      case "$fam" in v4) bin=iptables ;; *) bin=ip6tables ;; esac
      n="$("$bin" -S "$chain" 2>/dev/null | grep '^-A ' | awk -v want="-A $chain $text" '$0 == want { print NR; exit }')"
      rv_put "$OP" rule.engine ipt
      rv_put "$OP" rule.cmd "$bin"
      rv_put "$OP" rule.table filter
      rv_put "$OP" rule.chain "$chain"
      rv_put "$OP" rule.pos "$n"
      rv_put "$OP" rule.saved "-A $chain $text"
      SNAP_POS="$bin $chain $n"
      ;;
    ufw) rv_put "$OP" rule.engine ufw ;;
    firewalld) rv_put "$OP" rule.engine fwd ;;
  esac
}

# snapshot_current: records the rule that now stands where the old one was, so a revert can take it out.
snapshot_current() {
  local bin chain n fam tbl chn h
  [ "$ARMED" = 1 ] || return 0
  case "$BACKEND" in
    nftables)
      # shellcheck disable=SC2086
      set -- $SNAP_POS
      fam="$1" tbl="$2" chn="$3" h="$4"
      rv_put "$OP" rule.current "$(nft_live "$fam" "$tbl" "$chn" "$h")" ;;
    iptables)
      # shellcheck disable=SC2086
      set -- $SNAP_POS
      bin="$1" chain="$2" n="$3"
      rv_put "$OP" rule.current "$("$bin" -S "$chain" 2>/dev/null | grep '^-A ' | sed -n "${n}p")" ;;
  esac
}

# shellcheck disable=SC2329 # rv_keep runs it
# keep_persist makes what the change left permanent: it runs while the keep holds the change lock.
keep_persist() {
  NO_PERSIST=0
  case "$BACKEND" in
    nftables) if have nft && nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then nft_persist; fi ;;
    iptables) ipt_persist ;;
  esac
  return 0
}

# change_result OUTPUT sets the change the result reports from what the library printed.
change_result() {
  local line code detail st dl=""
  line="$(printf '%s\n' "$1" | sed -n 's/^RV_RESULT //p' | tail -n 1)"
  code="${line%% *}"
  detail="${line#"$code"}"
  detail="${detail# }"
  case "$code" in
    kept | already_kept) st=kept ;;
    already_reverted) st=already_reverted ;;
    reverted) st=reverted ;;
    revert_failed) st=revert_failed ;;
    status)
      st="$(printf '%s\n' "$1" | sed -n 's/^state=//p' | head -n 1)"
      dl="$(printf '%s\n' "$1" | sed -n 's/^deadline=//p' | head -n 1)"
      case "$st" in arming) st=armed ;; armed | kept | reverting | reverted | revert_failed) ;; *) st=unknown ;; esac
      detail="$(printf '%s\n' "$1" | sed -n 's/^result=//p' | tr '\n' ' ' | head -c 300)" ;;
    *) st=unknown ;;
  esac
  [ "$detail" != "$OP" ] || detail=""
  change_json "$st" "$dl" "$detail"
}

# replace_checks: the checks a new rule passes before it replaces another (the ones rule_add makes).
rule_checks() {
  ru_check
  check_rule_for_backend
  would_cut_ssh && refuse would_cut_ssh "That rule would block SSH (port $SSH_HIT) from everywhere; add an address to limit it."
  would_cut_agent && refuse would_cut_agent "That rule would cut this computer off from EasyRMM: $AGENT_WHY. Nothing was changed. Limit the rule to other addresses or ports."
  return 0
}

# @@POLICY@@

# main -----------------------------------------------------------------
[ "$(id -u)" = 0 ] || fail "The firewall module must run as root."
case "$action" in
  status | rules | rule_add | rule_remove | rule_replace | template_apply | change_keep | change_revert | change_status | policy_ports | policy_preview | policy_apply | policy_undo | policy_keep | policy_revert | policy_status) ;;
  *) fail "Unknown action." ;;
esac
read_args "$@"
detect
# Nothing is moved or saved while a change is open: a revert must find things as the change left them.
if [ "$action" != status ]; then
  case "$action" in policy_*) ;; *)
    if type rv_busy >/dev/null 2>&1 && rv_busy >/dev/null 2>&1; then :; else nft_migrate || true; fi ;;
  esac
fi

case "$action" in
  status)
    emit true "" "" no
    ;;
  rules)
    check_supported
    load_rules
    emit true "" "$NRULES rules" yes
    ;;
  policy_*)
    policy_main
    ;;
  rule_add)
    check_supported
    busy_check
    rule_checks
    if ! backend_do add; then
      load_rules
      emit false "The rule was not added. $NOTE" "" yes
      exit 0
    fi
    load_rules
    emit true "" "Rule added." yes
    ;;
  rule_remove)
    check_supported
    busy_check
    { [ -n "$RULE_ID" ] && [ "${#RULE_ID}" -le 600 ]; } || fail "Give the id of the rule to remove."
    backend_do guard "$RULE_ID" || true
    if [ "$BACKEND" = firewalld ]; then fwd_layers "$RULE_ID"; fi
    # shellcheck disable=SC2046
    arm_change fw-rule $(change_files "$RULE_ID")
    snapshot_rule remove "$RULE_ID"
    if ! backend_do del "$RULE_ID"; then
      abandon_change
      load_rules
      emit false "That rule is not in the firewall any more; the list was reloaded." "" yes
      exit 0
    fi
    [ "$ARMED" = 1 ] && change_json armed "$ARM_DEADLINE"
    load_rules
    emit true "" "Rule removed." yes
    ;;
  rule_replace)
    check_supported
    busy_check
    { [ -n "$RULE_ID" ] && [ "${#RULE_ID}" -le 600 ]; } || fail "Give the id of the rule to change."
    rule_checks
    REPLACING=1 NEEDED_VERB="changed that way"
    backend_do guard "$RULE_ID" || true
    if [ "$BACKEND" = firewalld ]; then fwd_layers "$RULE_ID"; fi
    # shellcheck disable=SC2046
    arm_change fw-rule $(change_files "$RULE_ID")
    snapshot_rule replace "$RULE_ID"
    if ! backend_do replace "$RULE_ID"; then
      abandon_change
      load_rules
      emit false "The rule was not changed. ${NOTE:-It is not in the firewall any more; the list was reloaded.}" "" yes
      exit 0
    fi
    snapshot_current
    [ "$ARMED" = 1 ] && change_json armed "$ARM_DEADLINE"
    load_rules
    emit true "" "Rule changed." yes
    ;;
  change_keep | change_revert | change_status)
    [ -n "$OP" ] || fail "Give the operation ID of the change."
    have_rv || fail "The revert library is missing."
    case "$action" in
      change_keep) out="$(rv_keep "$OP" keep_persist)" ;;
      change_revert) out="$(rv_revert_now "$OP")" ;;
      *) out="$(rv_status "$OP")" ;;
    esac
    change_result "$out"
    emit true "" "" no
    ;;
  template_apply)
    case "$MODE" in check | apply | preview | prune) ;; *) fail "Mode must be check, apply, preview or prune." ;; esac
    check_supported
    { [ -z "$WANT_BACKEND" ] || [ "$WANT_BACKEND" = "$BACKEND" ]; } ||
      fail "The template is for $WANT_BACKEND; this computer's firewall is $BACKEND."
    [ "${#TEMPLATE[@]}" -le 64 ] || fail "A template has at most 64 rules."
    if [ "$MODE" = apply ] || [ "$MODE" = prune ]; then busy_check; fi
    # Validate every rule before changing anything.
    for t in "${TEMPLATE[@]}"; do
      set_rule_from_template "$t"
      ru_check
      check_rule_for_backend
      if [ "$MODE" = apply ] && would_cut_agent; then
        refuse would_cut_agent "A rule of the template would cut this computer off from EasyRMM: $AGENT_WHY. Nothing was changed."
      fi
    done
    keys="|"
    i=0
    failed=0
    for t in "${TEMPLATE[@]}"; do
      set_rule_from_template "$t"
      keys="$keys$(rule_key)|"
      err=""
      if [ "$MODE" = apply ] && ! backend_do has; then
        if would_cut_ssh; then
          err="would block SSH"
        else
          NOTE=""
          backend_do add || err="${NOTE:-not added}"
        fi
      fi
      if [ -n "$err" ]; then
        failed=1
        add_json ITEMS_JSON "{\"index\":$i,\"present\":false,\"error\":$(jstr "$err")}"
      elif backend_do has; then
        add_json ITEMS_JSON "{\"index\":$i,\"present\":true}"
      else
        add_json ITEMS_JSON "{\"index\":$i,\"present\":false}"
      fi
      i=$((i + 1))
    done
    # Rules EasyRMM added earlier that the template no longer holds (nftables
    # and iptables tag theirs). A preview lists them and says which must stay;
    # a prune removes the ones it was given that may go, after arming a change
    # that puts them back unless it is kept, so the extras it then reports are
    # what is left.
    EXTRA_KEYS=()
    if [ "$BACKEND" = nftables ] || [ "$BACKEND" = iptables ]; then
      list_extras
    fi
    if [ "$MODE" = prune ]; then
      [ "${#PRUNE_KEYS[@]}" -gt 0 ] || fail "Give the rules to remove from a preview."
      [ -n "$OP" ] || fail "A removal needs an operation ID."
      MODULE=linux_firewall_prune
      arm_change fw-prune
      for k in "${PRUNE_KEYS[@]}"; do
        printf '%s' "$k" | grep -Eq '^[0-9a-f]{12}$' || continue
        [[ " ${EXTRA_KEYS[*]} " == *" $k "* ]] || continue
        [ -z "$(key_reason "$k")" ] || continue
        remove_key "$k"
      done
      if [ "$PRUNED" -gt 0 ]; then
        REVERT_SECONDS="$WINDOW"
        change_json armed "$ARM_DEADLINE"
      else
        abandon_change
      fi
      list_extras
    fi
    for k in "${EXTRA_KEYS[@]}"; do add_json EXTRAS_JSON "$(jstr "$k")"; done
    if [ "$MODE" = preview ] || [ "$MODE" = prune ]; then describe_extras; fi
    load_rules
    if [ "$failed" = 1 ]; then
      emit false "Some of the template's rules were not applied." "" yes
    elif [ "$MODE" = prune ]; then
      emit true "" "$PRUNED extra rules removed. They come back in $REVERT_SECONDS seconds unless the change is kept." yes
    else
      emit true "" "Template checked." yes
    fi
    ;;
esac
exit 0
