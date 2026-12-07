# ---------------------------------------------------------------------------
# The firewall policy wizard (ADR-0101, FW3L). This text is part of the
# firewall script: it sits where linuxfw.sh has "# @@POLICY@@" and uses the
# script's own functions (jstr, ssh_ports, addr_in, guard_reason, nft_ensure,
# nft_persist and the keep-or-revert library, which the script runs under).
#
# Actions:
#   policy_ports    read the SSH ports (nothing changes)
#   policy_preview  say what the policy would do on this computer (nothing changes)
#   policy_apply    arm the revert, then apply the policy (persisted by policy_keep only)
#   policy_undo     arm the revert, then take the kept policy away
#   policy_keep     keep the open change: it becomes permanent
#   policy_revert   put the open change back now
#   policy_status   read the host's record of a change
#
# Words (never script text; each is checked here before it is used):
#   p-op=UUID   p-window=SECONDS   p-echo=any|management|block   p-vnet=1|0
#   p-sshport=PORT   p-mgmt=ADDRESS   p-allow=PROTO|PORT|FROM|ADDRESSES   p-drop=RULE_ID   p-ack=ID
#
# Backend support: nftables here. The policy is EasyRMM's own rules in its own
# table, "inet easyrmm_fw", at the end of the input chain: the allows, then
# the rules that drop new TCP and UDP. All of it goes in with one atomic nft
# batch, so the drop is never there without the allows.
# ---------------------------------------------------------------------------

P_OP="" P_WINDOW=600 P_ECHO=any P_VNET=1
P_SSHPORTS=() P_MGMT=() P_ALLOW=() P_DROP=() P_ACK=() P_UNPARSED=() P_CLEAN=()
P_REFUSALS="" P_WARNINGS="" P_FIRST_CODE="" P_FIRST_MSG=""
POLICY_JSON=""
CHANGE_JSON=""
POLICY_TAG="easyrmm:policy:"
# EASYRMM_FW_ROOT puts the iptables persistence files under another root (the tests).
IPT_ROOT="${EASYRMM_FW_ROOT:-}"
UFW_ROOT="${EASYRMM_FW_ROOT:-}"
POLICY_STATE="${EASYRMM_FW_STATE:-/var/lib/easyrmm-fw}/policy.json"

pol_addr_ok() { # an address, a network or a range such as 10.0.0.5-10.0.0.9
  case "$1" in "" | *[!0-9a-fA-F:./-]*) return 1 ;; esac
  [ "${#1}" -le 100 ]
}

# policy_arg WORD: reads one word of a policy action; fails for any other word.
policy_arg() {
  local w="$1" v
  case "$w" in
    p-op=*) v="${w#p-op=}"; printf '%s' "$v" | grep -Eq '^[0-9a-f-]{36}$' || fail "The operation ID is not valid."; P_OP="$v" ;;
    p-window=*) v="${w#p-window=}"; case "$v" in "" | *[!0-9]*) fail "The window must be a number of seconds." ;; esac
      { [ "$v" -ge 60 ] && [ "$v" -le 1800 ]; } || fail "The window is 1 to 30 minutes."; P_WINDOW="$v" ;;
    p-echo=*) v="${w#p-echo=}"; case "$v" in any | management | block) P_ECHO="$v" ;; *) fail "Ping must be any, management or block." ;; esac ;;
    p-vnet=*) v="${w#p-vnet=}"; case "$v" in 0 | 1) P_VNET="$v" ;; *) fail "Virtual networks must be 0 or 1." ;; esac ;;
    p-sshport=*) v="${w#p-sshport=}"; case "$v" in "" | *[!0-9]*) fail "An SSH port is not valid." ;; esac
      { [ "$v" -ge 1 ] && [ "$v" -le 65535 ]; } || fail "An SSH port is not valid."; P_SSHPORTS+=("$v") ;;
    p-mgmt=*) v="${w#p-mgmt=}"; pol_addr_ok "$v" || fail "A management address is not valid."; P_MGMT+=("$v") ;;
    p-allow=*) v="${w#p-allow=}"
      printf '%s' "$v" | grep -Eq '^(tcp|udp)\|[0-9]{1,5}(-[0-9]{1,5})?\|(any|local|management|custom)\|[0-9a-fA-F:./,-]*$' || fail "A service entry is not valid."
      P_ALLOW+=("$v") ;;
    p-drop=*) v="${w#p-drop=}"; { [ -n "$v" ] && [ "${#v}" -le 600 ]; } || fail "A rule ID is not valid."; P_DROP+=("$v") ;;
    p-clean=*) v="${w#p-clean=}"; rv_id_ok "$v" || fail "A change ID to clean is not valid."; P_CLEAN+=("$v") ;;
    p-ack=*) v="${w#p-ack=}"; { [ -n "$v" ] && [ "${#v}" -le 600 ]; } || fail "An acknowledged ID is not valid."; P_ACK+=("$v") ;;
    *) return 1 ;;
  esac
  return 0
}

pol_id8() { printf '%s' "$P_OP" | cut -c1-8; }

pol_refuse_add() { # pol_refuse_add CODE MESSAGE: one refusal of the preview
  [ -n "$P_FIRST_CODE" ] || { P_FIRST_CODE="$1"; P_FIRST_MSG="$2"; }
  add_json P_REFUSALS "{\"code\":$(jstr "$1"),\"message\":$(jstr "$2")}"
}
pol_warn() { add_json P_WARNINGS "$(jstr "$1")"; }

# pol_say OK ERROR: the result line of a policy action. POLICY_JSON and CHANGE_JSON are objects or empty.
pol_say() {
  local out
  out="{\"action\":$(jstr "$action"),\"ok\":$1,\"error\":$(jstr "$2"),"
  [ -z "$CODE" ] || out="$out\"code\":$(jstr "$CODE"),"
  out="$out\"message\":$(jstr "${3:-}"),\"backend\":$(jstr "$BACKEND"),\"layer\":$(jstr "$LAYER"),\"active\":$ACTIVE,"
  out="$out\"version\":$(jstr "$VERSION"),\"available\":[$AVAILABLE],\"persistent\":$PERSISTENT,\"note\":$(jstr "$NOTE")"
  [ -z "$POLICY_JSON" ] || out="$out,\"policy\":$POLICY_JSON"
  [ -z "$CHANGE_JSON" ] || out="$out,\"change\":$CHANGE_JSON"
  printf '%s%s}\n' "$PREFIX" "$out"
}

# pol_stop CODE MESSAGE: a refusal of the action. Nothing has been changed.
pol_stop() {
  CODE="$1"
  pol_say false "$2"
  exit 0
}

# ---------------------------------------------------------- what the host has ----

# pol_listening: "PROTO PORT ADDRESS PROCESS" for every socket that listens outside loopback.
pol_listening() {
  have ss || return 0
  ss -Hltunp 2>/dev/null | awk '
    {
      proto = ($1 ~ /^tcp/) ? "tcp" : "udp"
      local = $5; n = match(local, /:[0-9]+$/)
      if (n == 0) next
      port = substr(local, n + 1); addr = substr(local, 1, n - 1)
      gsub(/^\[|\]$/, "", addr)
      if (addr ~ /^127\./ || addr == "::1" || addr ~ /%lo$/) next
      proc = "-"
      if (match($0, /users:\(\("[^"]*"/)) proc = substr($0, RSTART + 9, RLENGTH - 10)
      print proto, port, addr, proc
    }' | sort -u
}

# pol_local_nets: the networks this computer is on, one per line.
pol_local_nets() {
  have ip || return 0
  {
    ip -o -4 route show scope link 2>/dev/null | awk '$1 ~ /\// && $1 !~ /^169\.254\./ { print $1 }'
    ip -o -6 route show 2>/dev/null | awk '$1 ~ /\// && $1 !~ /^fe80:/ && /proto kernel/ { print $1 }'
  } | sort -u
}

# pol_bridges: "NAME ADDRESS" for each virtual-network bridge whose DHCP or DNS listener runs on this computer.
pol_bridges() {
  have ip || return 0
  have ss || return 0
  local name addr listen
  listen="$(ss -Hlnu 2>/dev/null | awk '{ print $5 }'; ss -Hltn 2>/dev/null | awk '{ print $4 }')"
  ip -o -4 addr show 2>/dev/null | awk '{ split($4, a, "/"); print $2, a[1] }' | while read -r name addr; do
    case "$name" in virbr* | lxdbr* | docker0 | br-* | podman* | cni*) ;; *) continue ;; esac
    if printf '%s\n' "$listen" | grep -Eq "(^|[^0-9])(${addr//./\\.}|[0-9.*]+%${name}):(53|67)\$"; then
      printf '%s %s\n' "$name" "$addr"
    fi
  done
}

# pol_split ADDRESS...: P4 and P6 are the addresses by family, for an nft set.
pol_split() {
  local a
  P4="" P6=""
  for a in "$@"; do
    case "$a" in *:*) P6="${P6:+$P6, }$a" ;; *) P4="${P4:+$P4, }$a" ;; esac
  done
}

# pol_in_list ADDRESS ITEM...: the address is in one of the networks (ranges are not read here).
pol_in_list() {
  local ip="$1" n
  shift
  for n in "$@"; do
    case "$n" in *-*) continue ;; esac
    addr_in "$n" "$ip" && return 0
  done
  return 1
}

# pol_covers PROTO PORT ADDRESS: one of the spec's allows lets ADDRESS in on that port.
pol_covers() {
  local want_proto="$1" port="$2" ip="$3" spec proto range from addrs
  if [ "${#P_MGMT[@]}" -gt 0 ] && pol_in_list "$ip" "${P_MGMT[@]}"; then return 0; fi
  for spec in ${P_ALLOW[@]+"${P_ALLOW[@]}"}; do
    IFS='|' read -r proto range from addrs <<<"$spec"
    [ "$proto" = "$want_proto" ] && port_in_range "$range" "$port" || continue
    case "$from" in
      any) return 0 ;;
      local) # shellcheck disable=SC2046
        pol_in_list "$ip" $(pol_local_nets) && return 0 ;;
      management) [ "${#P_MGMT[@]}" -gt 0 ] && pol_in_list "$ip" "${P_MGMT[@]}" && return 0 ;;
      custom) # shellcheck disable=SC2046
        pol_in_list "$ip" $(printf '%s' "$addrs" | tr ',' ' ') && return 0 ;;
    esac
  done
  return 1
}

# pol_port_open PROTO PORT: one of the spec's allows (any source) names the port.
pol_port_open() {
  local spec proto range
  for spec in ${P_ALLOW[@]+"${P_ALLOW[@]}"}; do
    IFS='|' read -r proto range _ <<<"$spec"
    [ "$proto" = "$1" ] && port_in_range "$range" "$2" && return 0
  done
  return 1
}

# ------------------------------------------------------------------ iptables ----
# The policy in iptables: allows inserted at the top of INPUT (in order), the two drops appended, every rule
# tagged with a comment. One iptables-restore --noflush per family, so the drop is never there without the allows.
# Rules that were there before stay as they are and stay effective (iptables has no second ruleset to hide them).

pol_ipt_bins() { # the binaries: iptables, and ip6tables when it is there
  echo iptables
  have ip6tables && echo ip6tables
}

# pol_ipt_src ADDRESS FAMILY: the words that match the source, or nothing when the address is of the other family.
pol_ipt_src() {
  case "$1" in *:*) [ "$2" = 6 ] || return 0 ;; *) [ "$2" = 4 ] || return 0 ;; esac
  case "$1" in
    *-*) printf '%s\n' -m iprange --src-range "$1" ;;
    *) printf '%s\n' -s "$1" ;;
  esac
}

# pol_ipt_rules FAMILY: the rules of the policy for iptables (4) or ip6tables (6), one per line:
# "I" or "A", then the words after the chain.
pol_ipt_rules() {
  local fam="$1" t c spec proto port from addrs a src list names bridge b
  t="$POLICY_TAG$(pol_id8)"
  c="-m comment --comment $t"
  echo "I -m conntrack --ctstate ESTABLISHED,RELATED $c -j ACCEPT"
  echo "I -i lo $c -j ACCEPT"
  if [ "$fam" = 4 ]; then echo "I -p udp --sport 67 --dport 68 $c -j ACCEPT"; else echo "I -p udp --sport 547 --dport 546 $c -j ACCEPT"; fi
  local icmp="icmp --icmp-type echo-request"
  [ "$fam" = 4 ] || icmp="icmpv6 --icmpv6-type echo-request"
  case "$P_ECHO" in
    management)
      for a in ${P_MGMT[@]+"${P_MGMT[@]}"}; do
        src="$(pol_ipt_src "$a" "$fam" | tr '\n' ' ')"
        [ -z "$src" ] || echo "I -p $icmp $src$c -j ACCEPT"
      done
      echo "I -p $icmp $c -j DROP"
      ;;
    block) echo "I -p $icmp $c -j DROP" ;;
  esac
  for spec in ${P_ALLOW[@]+"${P_ALLOW[@]}"}; do
    IFS='|' read -r proto port from addrs <<<"$spec"
    port="${port/-/:}"
    case "$from" in
      any) echo "I -p $proto --dport $port $c -j ACCEPT"; continue ;;
      local) list="$(pol_local_nets)" ;;
      management) list="$(printf '%s\n' ${P_MGMT[@]+"${P_MGMT[@]}"})" ;;
      custom) list="$(printf '%s' "$addrs" | tr ',' '\n')" ;;
    esac
    while IFS= read -r a; do
      [ -n "$a" ] || continue
      src="$(pol_ipt_src "$a" "$fam" | tr '\n' ' ')"
      [ -z "$src" ] || echo "I -p $proto --dport $port $src$c -j ACCEPT"
    done <<EOT
$list
EOT
  done
  for a in ${P_MGMT[@]+"${P_MGMT[@]}"}; do
    src="$(pol_ipt_src "$a" "$fam" | tr '\n' ' ')"
    [ -z "$src" ] || echo "I $src$c -j ACCEPT"
  done
  if [ "$P_VNET" = 1 ] && [ "$fam" = 4 ]; then
    while read -r bridge b; do
      [ -n "$bridge" ] || continue
      echo "I -i $bridge -p udp -m multiport --dports 53,67,68 $c -j ACCEPT"
      echo "I -i $bridge -p tcp --dport 53 $c -j ACCEPT"
    done < <(pol_bridges)
  fi
  echo "A -p tcp --tcp-flags SYN,RST,ACK SYN $c -j DROP"
  echo "A -p udp -m conntrack --ctstate NEW $c -j DROP"
}

# pol_ipt_old BIN: the rules of an earlier policy in INPUT, as -D lines.
pol_ipt_old() {
  "$1" -S INPUT 2>/dev/null | awk -v tag="$POLICY_TAG" 'index($0, tag) && /^-A INPUT / { sub(/^-A /, "-D "); print }'
}

# pol_ipt_file BIN FILE [install]: the restore file for one family (without "install" it only takes the old rules away).
pol_ipt_file() {
  local bin="$1" f="$2" fam=4 kind n=0 rest line
  [ "$bin" = ip6tables ] && fam=6
  {
    echo "*filter"
    pol_ipt_old "$bin"
    if [ "${3:-}" = install ]; then
      while IFS= read -r line; do
        kind="${line%% *}" rest="${line#* }"
        if [ "$kind" = I ]; then
          n=$((n + 1))
          echo "-I INPUT $n $rest"
        else
          echo "-A INPUT $rest"
        fi
      done < <(pol_ipt_rules "$fam")
    fi
    echo "COMMIT"
  } >"$f"
}

pol_ipt_present() { # an earlier policy is in INPUT
  local b
  for b in $(pol_ipt_bins); do [ -z "$(pol_ipt_old "$b")" ] || return 0; done
  return 1
}

pol_ipt_verify() { # every family has all its rules and ends in the drops
  local b fam want got last
  for b in $(pol_ipt_bins); do
    fam=4
    [ "$b" = ip6tables ] && fam=6
    want="$(pol_ipt_rules "$fam" | grep -c .)"
    got="$("$b" -S INPUT 2>/dev/null | grep -c -- "$POLICY_TAG")"
    last="$("$b" -S INPUT 2>/dev/null | grep '^-A INPUT ' | tail -n 1)"
    [ "$want" = "$got" ] && printf '%s' "$last" | grep -q -- '-j DROP' || return 1
  done
}

pol_ipt_persist() { # the kept rules go to the computer's iptables files, v4 and v6
  local f4="" f6=""
  if [ -d "$IPT_ROOT/etc/iptables" ]; then f4="$IPT_ROOT/etc/iptables/rules.v4" f6="$IPT_ROOT/etc/iptables/rules.v6"; fi
  if [ -f "$IPT_ROOT/etc/sysconfig/iptables" ]; then f4="$IPT_ROOT/etc/sysconfig/iptables" f6="$IPT_ROOT/etc/sysconfig/ip6tables"; fi
  [ -n "$f4" ] || return 1
  iptables-save >"$f4.new" && mv -f "$f4.new" "$f4" || return 1
  if have ip6tables-save; then ip6tables-save >"$f6.new" && mv -f "$f6.new" "$f6" || return 1; fi
}

# pol_has_range: a management or typed address is a range (a-b), which firewalld and ufw cannot take.
pol_has_range() {
  local m spec addrs
  for m in ${P_MGMT[@]+"${P_MGMT[@]}"}; do case "$m" in *-*) return 0 ;; esac; done
  for spec in ${P_ALLOW[@]+"${P_ALLOW[@]}"}; do
    IFS='|' read -r _ _ _ addrs <<<"$spec"
    case "$addrs" in *-*) return 0 ;; esac
  done
  return 1
}

# ------------------------------------------------------------------ firewalld ----
# firewalld already blocks what its zone does not allow, so the policy only adds: ports (any source), rich rules
# (a scope), and the management networks as sources of the trusted zone. All of it is runtime until the change is
# kept (then --permanent). What an addition already there is left alone and not recorded, so a revert never
# removes what was not ours.

POLICY_FWD="${EASYRMM_FW_STATE:-/var/lib/easyrmm-fw}/policy.fwd"

# pol_fwd_adds: "ZONE<TAB>KIND<TAB>VALUE" for each addition of the policy.
pol_fwd_adds() {
  local z spec proto port from addrs list a fam m
  z="$(firewall-cmd --get-default-zone 2>/dev/null)"
  for spec in ${P_ALLOW[@]+"${P_ALLOW[@]}"}; do
    IFS='|' read -r proto port from addrs <<<"$spec"
    case "$from" in
      any) printf '%s\tport\t%s/%s\n' "$z" "$port" "$proto"; continue ;;
      local) list="$(pol_local_nets)" ;;
      management) list="$(printf '%s\n' ${P_MGMT[@]+"${P_MGMT[@]}"})" ;;
      custom) list="$(printf '%s' "$addrs" | tr ',' '\n')" ;;
    esac
    while IFS= read -r a; do
      [ -n "$a" ] || continue
      fam=ipv4
      case "$a" in *:*) fam=ipv6 ;; esac
      printf '%s\trich-rule\trule family="%s" source address="%s" port port="%s" protocol="%s" accept\n' "$z" "$fam" "$a" "$port" "$proto"
    done <<EOT
$list
EOT
  done
  for m in ${P_MGMT[@]+"${P_MGMT[@]}"}; do printf 'trusted\tsource\t%s\n' "$m"; done
}

# pol_fwd_open: "PROTO PORT" of every port the default zone opens now (ports and services).
pol_fwd_open() {
  local z sv
  z="$(firewall-cmd --get-default-zone 2>/dev/null)"
  firewall-cmd --zone="$z" --list-ports 2>/dev/null | tr ' ' '\n' | sed -n 's/^\([0-9-]*\)\/\(tcp\|udp\)$/\2 \1/p'
  for sv in $(firewall-cmd --zone="$z" --list-services 2>/dev/null); do
    firewall-cmd --service="$sv" --get-ports 2>/dev/null | tr ' ' '\n' | sed -n 's/^\([0-9-]*\)\/\(tcp\|udp\)$/\2 \1/p'
  done
}

pol_fwd_install() {
  local z k v
  while IFS="$RV_TAB" read -r z k v; do
    [ -n "$k" ] || continue
    if firewall-cmd --zone="$z" "--query-$k=$v" >/dev/null 2>&1; then continue; fi
    rv_record "$P_OP" fwd.add "$z$RV_TAB$k$RV_TAB$v"
    firewall-cmd --zone="$z" "--add-$k=$v" >/dev/null 2>&1 || { echo "firewalld refused $k $v"; return 1; }
  done < <(pol_fwd_adds)
}

pol_fwd_each() { # pol_fwd_each FILE COMMAND...: the command for each "ZONE KIND VALUE" line of the file
  local f="$1" z k v
  shift
  while IFS="$RV_TAB" read -r z k v; do
    [ -n "$k" ] || continue
    "$@" "$z" "$k" "$v" || return 1
  done <"$f"
}
pol_fwd_q() { firewall-cmd --zone="$1" "--query-$2=$3" >/dev/null 2>&1; }
pol_fwd_nq() { ! pol_fwd_q "$@"; }
pol_fwd_rm() { firewall-cmd --zone="$1" "--remove-$2=$3" >/dev/null 2>&1; }
pol_fwd_rmp() { firewall-cmd --permanent --zone="$1" "--remove-$2=$3" >/dev/null 2>&1; }
pol_fwd_addp() { firewall-cmd --permanent --zone="$1" "--add-$2=$3" >/dev/null 2>&1; }

pol_fwd_present() { # any addition of a kept policy is live
  local z k v
  [ -s "$POLICY_FWD" ] || return 1
  while IFS="$RV_TAB" read -r z k v; do
    [ -n "$k" ] || continue
    pol_fwd_q "$z" "$k" "$v" && return 0
  done <"$POLICY_FWD"
  return 1
}

# ------------------------------------------------------------------------ ufw ----
# ufw is already on, with its rules written at once; the revert is ufw's own deletes (tagged), and for an undo the
# saved files and a reload. Nothing here turns ufw on.

POLICY_UFW_DEFAULT="${EASYRMM_FW_STATE:-/var/lib/easyrmm-fw}/policy.ufwdefault"

# pol_ufw_rules: the words after "ufw" for each rule of the policy, one rule a line.
pol_ufw_rules() {
  local c spec proto port from addrs list a m bridge b
  c="comment easyrmm-policy-$(pol_id8)"
  for spec in ${P_ALLOW[@]+"${P_ALLOW[@]}"}; do
    IFS='|' read -r proto port from addrs <<<"$spec"
    port="${port/-/:}"
    case "$from" in
      any) echo "allow $port/$proto $c"; continue ;;
      local) list="$(pol_local_nets)" ;;
      management) list="$(printf '%s\n' ${P_MGMT[@]+"${P_MGMT[@]}"})" ;;
      custom) list="$(printf '%s' "$addrs" | tr ',' '\n')" ;;
    esac
    while IFS= read -r a; do
      [ -n "$a" ] || continue
      echo "allow from $a to any port $port proto $proto $c"
    done <<EOT
$list
EOT
  done
  for m in ${P_MGMT[@]+"${P_MGMT[@]}"}; do echo "allow from $m $c"; done
  if [ "$P_VNET" = 1 ]; then
    while read -r bridge b; do
      [ -n "$bridge" ] || continue
      echo "allow in on $bridge to any port 53,67,68 proto udp $c"
      echo "allow in on $bridge to any port 53 proto tcp $c"
    done < <(pol_bridges)
  fi
  echo "default deny incoming"
}

pol_ufw_tagged() { ufw status numbered 2>/dev/null | grep -c "# *easyrmm-policy-"; }

pol_ufw_install() {
  local line err
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    # shellcheck disable=SC2086 # validated words, globbing is off
    err="$(ufw $line 2>&1)" || { printf '%s' "$err" | head -c 150 | tr '\n' ' '; return 1; }
  done < <(pol_ufw_rules)
}

pol_ufw_remove() { # every tagged rule, highest number first
  local n i=0
  while [ "$i" -lt 1000 ]; do
    i=$((i + 1))
    n="$(ufw status numbered 2>/dev/null | sed -n 's/^\[ *\([0-9][0-9]*\)\].*# *easyrmm-policy-.*$/\1/p' | tail -n 1)"
    [ -n "$n" ] || break
    ufw --force delete "$n" >/dev/null 2>&1 || return 1
  done
  local def
  def="$(cat "$POLICY_UFW_DEFAULT" 2>/dev/null)"
  ufw default "${def:-allow}" incoming >/dev/null 2>&1 || return 1
}

# ------------------------------------------------- existing allow rules (nft) ----

# pol_existing: the accept rules of the other tables' input chains: "FAMILY TABLE CHAIN HANDLE<TAB>TEXT".
pol_existing() {
  have nft || return 0
  nft -a list ruleset 2>/dev/null | awk -v ourtbl="$NFT_TABLE" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    /^table / { fam = $2; tbl = $3; chain = ""; hook = 0; next }
    /^\tchain / { chain = $2; hook = 0; next }
    chain != "" && /^\t\t/ {
      line = trim($0)
      if (line ~ /^type /) { hook = (line ~ /hook input/); next }
      if (!hook) next
      if (fam != "ip" && fam != "ip6" && fam != "inet") next
      if (tbl == ourtbl && fam == "inet") next
      if (!match(line, /# handle [0-9]+$/)) next
      h = substr(line, RSTART + 9); line = trim(substr(line, 1, RSTART - 1))
      if (line !~ /(^|[ \t])accept$/ && line !~ /(^|[ \t])accept[ \t]/) next
      printf "%s %s %s %s\t%s\n", fam, tbl, chain, h, line
    }
    /^\t}/ { chain = ""; hook = 0 }
    /^}/ { chain = "" }'
}

# pol_import_text TEXT: the rule as it goes into our table: no counter, no old comment.
pol_import_text() {
  printf '%s' "$1" | sed -e 's/ counter packets [0-9]* bytes [0-9]*//' -e 's/ counter$//' -e 's/ comment "[^"]*"//'
}

# pol_unparsed_reason TEXT: why a rule cannot be copied (empty when it can).
pol_unparsed_reason() {
  case "$1" in
    *@* | *vmap* | *" map "* | *numgen* | *" jump "* | *" goto "* | *queue* | *" set "* | *" update "* | *" add "*)
      echo "It uses a set, a map or another chain, which cannot be copied." ;;
  esac
}

# pol_existing_kind TEXT: "fixed", "mandatory" or "offered", and the reason for the first two.
pol_existing_kind() {
  local why
  case "$1" in
    *'ct state'*established* | *'ct state'*related*) echo "fixed|Return traffic is always allowed."; return ;;
    *'iifname "lo"'* | *'iif "lo"'* | *'iif lo'*) echo "fixed|Loopback is always allowed."; return ;;
  esac
  why="$(guard_reason "$1")"
  if [ -n "$why" ]; then echo "mandatory|$why"; return; fi
  echo "offered|"
}

# ----------------------------------------------------------------- the rule lines ----

# pol_lines: the rules of the policy, one per line, as they go after "add rule inet easyrmm_fw input".
# POL_EXISTING (tab text of pol_existing) says what to import.
pol_lines() {
  local tag spec proto port from addrs id text kind names bridge b c
  tag="$POLICY_TAG$(pol_id8)"
  c="comment \"$tag\""
  echo "ct state established,related accept $c"
  echo "iifname \"lo\" accept $c"
  echo "udp sport 67 udp dport 68 accept $c"
  echo "udp sport 547 udp dport 546 accept $c"
  case "$P_ECHO" in
    management)
      if [ "${#P_MGMT[@]}" -gt 0 ]; then
        pol_split "${P_MGMT[@]}"
        [ -z "$P4" ] || echo "ip saddr { $P4 } icmp type echo-request accept $c"
        [ -z "$P6" ] || echo "ip6 saddr { $P6 } icmpv6 type echo-request accept $c"
      fi
      echo "icmp type echo-request drop $c"
      echo "icmpv6 type echo-request drop $c"
      ;;
    block)
      echo "icmp type echo-request drop $c"
      echo "icmpv6 type echo-request drop $c"
      ;;
  esac
  for spec in ${P_ALLOW[@]+"${P_ALLOW[@]}"}; do
    IFS='|' read -r proto port from addrs <<<"$spec"
    case "$from" in
      any) echo "$proto dport $port accept $c"; continue ;;
      local) # shellcheck disable=SC2046
        pol_split $(pol_local_nets) ;;
      management) pol_split ${P_MGMT[@]+"${P_MGMT[@]}"} ;;
      custom) # shellcheck disable=SC2046
        pol_split $(printf '%s' "$addrs" | tr ',' ' ') ;;
    esac
    [ -z "$P4" ] || echo "ip saddr { $P4 } $proto dport $port accept $c"
    [ -z "$P6" ] || echo "ip6 saddr { $P6 } $proto dport $port accept $c"
  done
  if [ "${#P_MGMT[@]}" -gt 0 ]; then
    pol_split "${P_MGMT[@]}"
    [ -z "$P4" ] || echo "ip saddr { $P4 } accept $c"
    [ -z "$P6" ] || echo "ip6 saddr { $P6 } accept $c"
  fi
  if [ "$P_VNET" = 1 ]; then
    names=""
    while read -r bridge b; do
      [ -n "$bridge" ] || continue
      names="${names:+$names, }\"$bridge\""
    done < <(pol_bridges)
    if [ -n "$names" ]; then
      echo "iifname { $names } udp dport { 53, 67, 68 } accept $c"
      echo "iifname { $names } tcp dport 53 accept $c"
    fi
  fi
  while IFS="$(printf '\t')" read -r id text; do
    [ -n "$id" ] || continue
    kind="$(pol_existing_kind "$text")"
    case "${kind%%|*}" in fixed) continue ;; esac
    [ -z "$(pol_unparsed_reason "$text")" ] || continue
    if [ "${kind%%|*}" = offered ] && pol_dropped "$id"; then continue; fi
    echo "$(pol_import_text "$text") comment \"$POLICY_TAG""keep:$(pol_id8)\""
  done <<EOT
${POL_EXISTING:-}
EOT
  # The block: a TCP connection that starts (a SYN), and a UDP flow that starts. A TCP packet in the middle of a
  # connection that began before the policy is not blocked: conntrack does not know that connection yet, and
  # dropping it would cut the very session that is applying the policy.
  echo "tcp flags & (syn | ack) == syn drop $c"
  echo "ct state new meta l4proto udp drop $c"
}

pol_dropped() { # the operator turned this existing rule off
  local d
  for d in ${P_DROP[@]+"${P_DROP[@]}"}; do [ "$d" = "$1" ] && return 0; done
  return 1
}
pol_acked() {
  local d
  for d in ${P_ACK[@]+"${P_ACK[@]}"}; do [ "$d" = "$1" ] && return 0; done
  return 1
}

# pol_old_handles: the handles of the policy's rules in our input chain now.
pol_old_handles() {
  nft -a list chain inet "$NFT_TABLE" input 2>/dev/null | awk -v tag="$POLICY_TAG" '
    index($0, "comment \"" tag) && match($0, /# handle [0-9]+$/) { print substr($0, RSTART + 9) }'
}

# pol_batch FILE: writes the nft batch that puts the policy in (the old policy's rules go in the same batch).
pol_batch() {
  local h line
  {
    echo "add table inet $NFT_TABLE"
    echo "add chain inet $NFT_TABLE input { type filter hook input priority -10; policy accept; }"
    for h in $(pol_old_handles); do echo "delete rule inet $NFT_TABLE input handle $h"; done
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      echo "add rule inet $NFT_TABLE input $line"
    done < <(pol_lines)
  } >"$1"
}

# ------------------------------------------------------------------- the analysis ----

# pol_analyse: looks at the computer and the spec, and fills the preview's lists and refusals.
pol_analyse() {
  local proto port addr proc kind why id text sp ok
  P_REFUSALS="" P_WARNINGS="" P_FIRST_CODE="" P_FIRST_MSG="" P_UNPARSED=()
  LISTEN_JSON="" WILLBLOCK_JSON="" SESSIONS_JSON="" BRIDGES_JSON="" EXISTING_JSON="" UNPARSED_JSON="" SERVERS_JSON=""
  POL_EXISTING=""
  [ "$BACKEND" != nftables ] || POL_EXISTING="$(pol_existing)"

  # What stops the wizard before it looks further.
  if [ "$BACKEND" = none ]; then :; elif ! printf %s "$BACKEND" | grep -Eq "^(nftables|iptables|firewalld|ufw)$"; then
    pol_refuse_add backend_not_supported "The policy wizard does not work with $BACKEND on this computer yet."
  fi
  if [ "$BACKEND" = none ] || { [ "$BACKEND" = nftables ] && ! have nft; }; then
    pol_refuse_add no_firewall_tool "No firewall tool was found on this computer."
  fi
  local rv
  if rv="$(rv_systemd_ok)"; then
    :
  else
    case "$rv" in
      *container*) pol_refuse_add container "This computer is a container: its firewall belongs to the host, and a revert timer would not outlive it." ;;
      *) pol_refuse_add revert_unavailable "This computer cannot put a change back by itself (systemd is not running here), so nothing is changed." ;;
    esac
  fi
  if rv="$(rv_busy)"; then
    pol_refuse_add revert_pending "This computer has a change that is not yet kept ($(printf '%s' "$rv" | cut -c1-8)). Keep it or revert it first."
  fi
  if pol_replace_blocked; then
    pol_refuse_add policy_exists "An earlier EasyRMM policy is in place. Take it away first."
  fi
  if [ "$BACKEND" = firewalld ]; then
    local zt
    zt="$(firewall-cmd --zone="$(firewall-cmd --get-default-zone 2>/dev/null)" --get-target 2>/dev/null)"
    [ "$zt" != ACCEPT ] || pol_refuse_add zone_accepts "The default zone accepts everything by its target. Change that in firewalld first."
    pol_has_range && pol_refuse_add range_not_supported "firewalld cannot take an address range here. Use networks such as 10.0.0.0/24."
    pol_warn "Ping settings are not applied on firewalld; its zone decides."
  fi
  if [ "$BACKEND" = ufw ]; then
    pol_warn "Ping settings are not applied on ufw; its own rules decide."
    pol_has_range && pol_refuse_add range_not_supported "ufw cannot take an address range here. Use networks such as 10.0.0.0/24."
  fi
  if [ -f "$HARDENING_NFT_FILE" ] || { have nft && nft list table inet "$OLD_NFT_TABLE" 2>/dev/null | grep -q 'policy drop\|drop$'; }; then
    pol_refuse_add managed_elsewhere "EasyRMM's hardening already manages this computer's firewall; use that step instead."
  fi
  if [ -d /etc/csf ] || have csf; then pol_refuse_add managed_elsewhere "CSF (ConfigServer Security & Firewall) manages this computer's firewall."; fi
  if have pve-firewall || [ -e /etc/pve/firewall ]; then pol_refuse_add managed_elsewhere "This is a Proxmox VE host: pve-firewall manages its firewall."; fi
  if have systemctl && systemctl is-active --quiet kubelet.service 2>/dev/null; then pol_refuse_add managed_elsewhere "This is a Kubernetes node: its firewall belongs to the cluster."; fi
  if have systemctl && systemctl is-active --quiet crowdsec-firewall-bouncer.service 2>/dev/null; then
    pol_refuse_add managed_elsewhere "CrowdSec's firewall bouncer manages part of this computer's firewall."
  fi

  # SSH: every port sshd uses must stay open to someone.
  local sshp any_ssh=0 mgmt=0
  sshp="$(ssh_ports)"
  [ "${#P_MGMT[@]}" -gt 0 ] && mgmt=1
  # The ports the server built the policy on must be every port sshd uses now. If sshd has another, the policy
  # was not made for it: refuse, and report the real ports so that the next preview is built on them.
  if [ "${#P_SSHPORTS[@]}" -gt 0 ]; then
    for sp in $sshp; do
      case " ${P_SSHPORTS[*]} " in *" $sp "*) ;; *)
        pol_refuse_add ssh_ports_changed "SSH also listens on port $sp, which this policy was not made for. Nothing was changed. Preview it again."
        ;;
      esac
    done
  fi
  for sp in $sshp; do
    local spec proto range from
    for spec in ${P_ALLOW[@]+"${P_ALLOW[@]}"}; do
      IFS='|' read -r proto range from _ <<<"$spec"
      [ "$proto" = tcp ] && [ "$from" = any ] && port_in_range "$range" "$sp" && any_ssh=1
    done
  done
  if [ "$any_ssh" = 0 ] && [ "$mgmt" = 0 ]; then
    pol_refuse_add no_way_in "No way in is left: allow SSH from anywhere, or add a management network."
  fi
  for sp in $sshp; do
    local found=0
    for spec in ${P_ALLOW[@]+"${P_ALLOW[@]}"}; do
      IFS='|' read -r proto range from _ <<<"$spec"
      [ "$proto" = tcp ] && port_in_range "$range" "$sp" && found=1
    done
    if [ "$found" = 0 ] && [ "$mgmt" = 0 ]; then
      pol_refuse_add no_way_in "SSH listens on port $sp, and the policy does not allow it."
    fi
  done

  # Sessions open now.
  local peer
  for sp in $sshp; do
    while IFS= read -r peer; do
      [ -n "$peer" ] || continue
      if pol_covers tcp "$sp" "$peer"; then ok=true; else ok=false; fi
      add_json SESSIONS_JSON "{\"protocol\":\"tcp\",\"port\":$(jstr "$sp"),\"from\":$(jstr "$peer"),\"covered\":$ok}"
    done < <(have ss && ss -Htn state established "( sport = :$sp )" 2>/dev/null | awk '{print $NF}' | sed -e 's/:[0-9]*$//' -e 's/^\[//' -e 's/\]$//' | sort -u)
  done

  # Bridges.
  local bn ba
  while read -r bn ba; do
    [ -n "$bn" ] || continue
    add_json BRIDGES_JSON "{\"name\":$(jstr "$bn"),\"address\":$(jstr "$ba")}"
  done < <(pol_bridges)

  # Listening sockets, and which of them the policy would block.
  while read -r proto port addr proc; do
    [ -n "$proto" ] || continue
    add_json LISTEN_JSON "{\"protocol\":$(jstr "$proto"),\"port\":$(jstr "$port"),\"address\":$(jstr "$addr"),\"process\":$(jstr "$proc")}"
    case "$proto:$port" in udp:68 | udp:546) continue ;; esac
    if pol_port_open "$proto" "$port"; then continue; fi
    if [ "$BACKEND" = firewalld ] && pol_fwd_open | grep -q "^$proto .*\b$port\b"; then continue; fi
    case "$addr" in *%*) [ "$P_VNET" = 1 ] && continue ;; esac
    if [ "$P_VNET" = 1 ] && [ -n "$BRIDGES_JSON" ]; then
      case "$port" in 53 | 67) continue ;; esac
    fi
    if printf '%s\n' "$POL_EXISTING" | grep -Eq "${proto} dport (\{[^}]*[ ,{]|)${port}([ ,}]|\$)|dport ${port}[ ,}]"; then continue; fi
    add_json WILLBLOCK_JSON "{\"protocol\":$(jstr "$proto"),\"port\":$(jstr "$port"),\"address\":$(jstr "$addr"),\"process\":$(jstr "$proc")}"
  done < <(pol_listening)

  # Existing allow rules.
  while IFS="$(printf '\t')" read -r id text; do
    [ -n "$id" ] || continue
    kind="$(pol_existing_kind "$text")"
    why="${kind#*|}"
    kind="${kind%%|*}"
    if [ "$kind" = fixed ]; then continue; fi
    why="${why:-}"
    local reason offered=true
    reason="$(pol_unparsed_reason "$text")"
    if [ -n "$reason" ]; then
      P_UNPARSED+=("$id")
      add_json UNPARSED_JSON "{\"id\":$(jstr "$id"),\"text\":$(jstr "$text"),\"why\":$(jstr "$reason")}"
      continue
    fi
    [ "$kind" = offered ] || offered=false
    [ -z "$why" ] || why="$why It stays."
    add_json EXISTING_JSON "{\"id\":$(jstr "$id"),\"text\":$(jstr "$text"),\"offered\":$offered,\"why\":$(jstr "$why")}"
  done <<EOT
$POL_EXISTING
EOT

  # Server addresses, as this computer sees them.
  local a
  for a in $(agent_addrs | sort -u); do add_json SERVERS_JSON "$(jstr "$a")"; done

  if have nft && nft list ruleset 2>/dev/null | awk -v ourtbl="$NFT_TABLE" '
      /^table / { tbl = $3; next }
      /hook input/ && /policy drop/ && tbl != ourtbl { found = 1 }
      END { exit !found }'; then
    pol_warn "Another ruleset on this computer drops what it does not allow. The policy cannot open a port that ruleset keeps closed."
  fi
  pol_warn "New TCP and UDP connections are blocked; connections open now keep working. GRE, ESP, IGMP, MLD and other protocols are not blocked. A UDP exchange that started just before the change may have to repeat."
  if have docker && [ -S /var/run/docker.sock ]; then
    pol_warn "Docker publishes ports through its own forwarding rules; this policy does not filter them."
  fi
  if [ "$P_VNET" = 0 ] && [ -n "$BRIDGES_JSON" ]; then
    pol_warn "Virtual networks on this computer lose DHCP and DNS."
  fi
}

# pol_after_json: the rules the policy puts in, as the operator reads them (without the tag).
pol_after_json() {
  local line out=""
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    line="$(printf '%s' "$line" | sed -e "s/ comment \"${POLICY_TAG}[^\"]*\"//" -e "s/ -m comment --comment ${POLICY_TAG}[0-9a-f]*//")"
    out="${out:+$out,}$(jstr "$line")"
  done < <(case "$BACKEND" in
    iptables) pol_ipt_rules 4 ;;
    firewalld) pol_fwd_adds | tr '\t' ' ' ;;
    ufw) pol_ufw_rules | sed 's/ comment easyrmm-policy-[0-9a-f]*//' ;;
    *) pol_lines ;;
  esac)
  printf '[%s]' "$out"
}

pol_before_json() {
  local out="" h
  if [ "$BACKEND" = iptables ]; then
    if pol_ipt_present; then out="$(jstr "An EasyRMM policy is in place already: take it away first.")"; else out="$(jstr "No EasyRMM policy: new connections are not blocked by EasyRMM.")"; fi
  elif [ "$BACKEND" = firewalld ] || [ "$BACKEND" = ufw ]; then
    if pol_present; then out="$(jstr "An EasyRMM policy is in place already: take it away first.")"; else out="$(jstr "No EasyRMM policy.")"; fi
  elif have nft && nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then
    if [ -n "$(pol_old_handles)" ]; then out="$(jstr "A policy from an earlier change is in place; it is replaced.")"; else out="$(jstr "No EasyRMM policy: new connections are not blocked by EasyRMM.")"; fi
  else
    out="$(jstr "No EasyRMM firewall table: new connections are not blocked by EasyRMM.")"
  fi
  printf '[%s]' "$out"
}

pol_summary_json() { # the plain-language list of what changes
  local out="" spec proto port from addrs m
  out="$(jstr "Block new inbound TCP and UDP connections that nothing below allows.")"
  out="$out,$(jstr "Allow return traffic, loopback and DHCP replies.")"
  for spec in ${P_ALLOW[@]+"${P_ALLOW[@]}"}; do
    IFS='|' read -r proto port from addrs <<<"$spec"
    case "$from" in custom) from="from $addrs" ;; any) from="from anywhere" ;; local) from="from local networks" ;; management) from="from the management networks" ;; esac
    out="$out,$(jstr "Allow $proto port $port $from.")"
  done
  for m in ${P_MGMT[@]+"${P_MGMT[@]}"}; do out="$out,$(jstr "Allow everything from $m.")"; done
  case "$P_ECHO" in management) out="$out,$(jstr "Answer ping from the management networks only.")" ;; block) out="$out,$(jstr "Do not answer ping.")" ;; esac
  printf '[%s]' "$out"
}

pol_policy_json() { # the preview object
  printf '{"backend":%s,"before":%s,"after":%s,"changes":%s,"listening":[%s],"willBlock":[%s],"sessions":[%s],"bridges":[%s],"existingAllows":[%s],"unparsed":[%s],"reloadDrops":[],"warnings":[%s],"refusals":[%s],"serverAddresses":[%s],"sshPorts":[%s]}' \
    "$(jstr "$BACKEND")" "$(pol_before_json)" "$(pol_after_json)" "$(pol_summary_json)" "$LISTEN_JSON" "$WILLBLOCK_JSON" "$SESSIONS_JSON" \
    "$BRIDGES_JSON" "$EXISTING_JSON" "$UNPARSED_JSON" "$P_WARNINGS" "$P_REFUSALS" "$SERVERS_JSON" "$(ssh_ports_found | while read -r p; do printf '%s,' "$(jstr "$p")"; done | sed 's/,$//')"
}

# ----------------------------------------------------------------------- change record ----

# pol_change_json OP [STATE]: the host's record of a change.
pol_change_json() {
  local op="$1" st="${2:-}" dl="" detail="" base="${RV_BASE:-/var/lib/easyrmm-change}" epoch
  if [ -z "$st" ]; then
    st="$(cat "$base/$op/state" 2>/dev/null)"
    [ -n "$st" ] || st=unknown
  fi
  [ "$st" != arming ] || st=armed
  epoch="$(sed -n 's/^deadline=//p' "$base/$op/meta" 2>/dev/null | head -n 1)"
  case "$epoch" in "" | *[!0-9]*) ;; *) dl="$(date -u -d "@$epoch" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)" ;; esac
  detail="$(head -c 600 "$base/$op/result" 2>/dev/null | tr '\n' ' ')"
  CHANGE_JSON="{\"opId\":$(jstr "$op"),\"state\":$(jstr "$st"),\"deadline\":$(jstr "$dl"),\"detail\":$(jstr "$detail")}"
}

# pol_rv_code OUTPUT: the code of the last RV_RESULT line.
pol_rv_code() { printf '%s\n' "$1" | sed -n 's/^RV_RESULT \([a-z_]*\).*/\1/p' | tail -n 1; }
pol_rv_detail() { printf '%s\n' "$1" | sed -n 's/^RV_RESULT [a-z_]* \(.*\)$/\1/p' | tail -n 1; }

# pol_clean: removes the host's records of changes the server has settled (it names them: p-clean=) and, as the
# library does, those of seven days ago. A record that is open, or the one being made, is never removed.
pol_clean() {
  local op st base="${RV_BASE:-/var/lib/easyrmm-change}"
  for op in ${P_CLEAN[@]+"${P_CLEAN[@]}"}; do
    [ "$op" != "$P_OP" ] || continue
    [ "$(cat "$base/current" 2>/dev/null)" != "$op" ] || continue
    st="$(rv_state "$op")"
    case "$st" in kept | reverted) ;; *) continue ;; esac
    rv_unit_cleanup "$op"
    rm -rf "${base:?}/${op:?}"
  done
  rv_clean >/dev/null
}

# pol_persist: makes the kept policy permanent: our table in its file, loaded at boot, and a record of what it holds.
pol_persist() {
  local rt="${RV_BASE:-/var/lib/easyrmm-change}/$1/runtime"
  case "$BACKEND" in
    iptables) pol_ipt_persist || return 1 ;;
    firewalld)
      if [ -f "$rt/pol.undo" ]; then
        pol_fwd_each "$POLICY_FWD" pol_fwd_rmp || return 1
        rm -f "$POLICY_FWD"
      elif [ -s "$rt/fwd.add" ]; then
        pol_fwd_each "$rt/fwd.add" pol_fwd_addp || return 1
        mkdir -p "$(dirname "$POLICY_FWD")" && chmod 700 "$(dirname "$POLICY_FWD")"
        cat "$rt/fwd.add" >"$POLICY_FWD" || return 1
      fi
      ;;
    ufw)
      mkdir -p "$(dirname "$POLICY_UFW_DEFAULT")" && chmod 700 "$(dirname "$POLICY_UFW_DEFAULT")"
      if [ -s "$rt/ufw.default" ] && [ ! -f "$rt/pol.undo" ]; then cat "$rt/ufw.default" >"$POLICY_UFW_DEFAULT"; fi
      if [ -f "$rt/pol.undo" ]; then rm -f "$POLICY_UFW_DEFAULT"; fi
      ;;
    *) nft_persist || return 1 ;;
  esac
  mkdir -p "$(dirname "$POLICY_STATE")" 2>/dev/null && chmod 700 "$(dirname "$POLICY_STATE")" 2>/dev/null
  if pol_present; then
    printf '{"opId":%s,"keptAt":%s}\n' "$(jstr "$1")" "$(jstr "$(date -u '+%Y-%m-%dT%H:%M:%SZ')")" >"$POLICY_STATE.new" && mv -f "$POLICY_STATE.new" "$POLICY_STATE"
  else
    rm -f "$POLICY_STATE"
  fi
  # The folder is ours only while a policy is kept: it goes when nothing else (FW2's saved rules) is in it.
  rmdir "$(dirname "$POLICY_STATE")" 2>/dev/null || true
}

# ssh_banner_ok: every SSH port answers with an SSH banner (read over loopback).
pol_ssh_ok() {
  local sp line
  have timeout || return 0
  for sp in $(ssh_ports); do
    ss -Hltn "( sport = :$sp )" 2>/dev/null | grep -q . || continue
    line="$(timeout 5 bash -c "exec 3<>/dev/tcp/127.0.0.1/$sp && read -r -t 4 l <&3 && printf '%s' \"\$l\"" 2>/dev/null)" || return 1
    case "$line" in SSH-*) ;; *) return 1 ;; esac
  done
  return 0
}

# ----------------------------------------------------------- per-backend steps ----

pol_replace_blocked() { # iptables, firewalld and ufw cannot replace a policy that is on: the revert works by tag
  case "$BACKEND" in iptables | firewalld | ufw) pol_present ;; *) return 1 ;; esac
}

pol_present() { # an earlier policy is live on this computer
  case "$BACKEND" in
    iptables) pol_ipt_present ;;
    firewalld) pol_fwd_present ;;
    ufw) [ "$(pol_ufw_tagged)" -gt 0 ] ;;
    *) [ -n "$(pol_old_handles)" ] ;;
  esac
}

pol_arm() { # arms the revert (arm undo: a change that takes the policy away); stops with the reason when it cannot
  local out code
  case "$BACKEND" in
    iptables) out="$(rv_arm "$P_OP" firewall_policy "$P_WINDOW" fw-ipt "$IPT_ROOT/etc/iptables/rules.v4" "$IPT_ROOT/etc/iptables/rules.v6" "$IPT_ROOT/etc/sysconfig/iptables" "$IPT_ROOT/etc/sysconfig/ip6tables")" ;;
    firewalld) out="$(rv_arm "$P_OP" firewall_policy "$P_WINDOW" fw-firewalld)" ;;
    ufw)
      if [ "${1:-}" = undo ]; then
        out="$(rv_arm "$P_OP" firewall_policy "$P_WINDOW" fw-ufw "$UFW_ROOT/etc/ufw/user.rules" "$UFW_ROOT/etc/ufw/user6.rules" "$UFW_ROOT/etc/default/ufw")"
      else
        out="$(rv_arm "$P_OP" firewall_policy "$P_WINDOW" fw-ufw)"
      fi
      ;;
    *) out="$(rv_arm "$P_OP" firewall_policy "$P_WINDOW" fw-nft "$NFT_FILE")" ;;
  esac
  code="$(pol_rv_code "$out")"
  case "$code" in
    armed) ;;
    revert_pending) pol_stop revert_pending "This computer has a change that is not yet kept. Nothing was changed." ;;
    *) pol_stop "${code:-revert_unavailable}" "The revert could not be armed ($(pol_rv_detail "$out")), so nothing was changed." ;;
  esac
}

# pol_load MODE: MODE is check (nothing changes), install or remove. Prints the firewall's complaint and fails if it refuses.
pol_load() {
  local f="${TMPDIR:-/tmp}/easyrmm-policy.$$" b err="" rc=0 kind=install
  [ "$1" != remove ] || kind=remove
  if [ "$BACKEND" = firewalld ]; then
    [ "$1" != check ] || return 0
    if [ "$kind" = remove ]; then
      : >"${RV_BASE:-/var/lib/easyrmm-change}/$P_OP/runtime/fwd.readd"
      cat "$POLICY_FWD" >>"${RV_BASE:-/var/lib/easyrmm-change}/$P_OP/runtime/fwd.readd"
      pol_fwd_each "$POLICY_FWD" pol_fwd_rm || { echo "firewalld could not remove a rule"; return 1; }
      return 0
    fi
    pol_fwd_install
    return $?
  fi
  if [ "$BACKEND" = ufw ]; then
    [ "$1" != check ] || return 0
    if [ "$kind" = remove ]; then pol_ufw_remove || { echo "ufw could not remove a rule"; return 1; }; return 0; fi
    pol_ufw_install
    return $?
  fi
  if [ "$BACKEND" = iptables ]; then
    for b in $(pol_ipt_bins); do
      pol_ipt_file "$b" "$f.ipt" "$kind"
      if [ "$1" = check ]; then err="$("$b-restore" --test --noflush <"$f.ipt" 2>&1)" || rc=1
      else err="$("$b-restore" --noflush <"$f.ipt" 2>&1)" || rc=1; fi
      [ "$rc" = 0 ] || break
    done
    rm -f "$f.ipt"
  else
    if [ "$kind" = remove ]; then
      local h
      for h in $(pol_old_handles); do echo "delete rule inet $NFT_TABLE input handle $h"; done >"$f.nft"
    else
      [ "$1" = check ] || nft_ensure || { echo "the firewall table could not be made"; return 1; }
      pol_batch "$f.nft"
    fi
    if [ "$1" = check ]; then err="$(nft -c -f "$f.nft" 2>&1)" || rc=1; else err="$(nft -f "$f.nft" 2>&1)" || rc=1; fi
    rm -f "$f.nft"
  fi
  [ "$rc" = 0 ] || printf '%s' "$err" | head -c 200 | tr '\n' ' '
  return "$rc"
}

pol_verify() { # the policy is all there, the drop is last
  case "$BACKEND" in
    iptables) pol_ipt_verify; return ;;
    firewalld) pol_fwd_each "${RV_BASE:-/var/lib/easyrmm-change}/$P_OP/runtime/fwd.add" pol_fwd_q 2>/dev/null || [ ! -f "${RV_BASE:-/var/lib/easyrmm-change}/$P_OP/runtime/fwd.add" ]; return ;;
    ufw) { [ "$(pol_ufw_tagged)" -gt 0 ] || [ -z "$(pol_ufw_rules | grep -v '^default')" ]; } && ufw status verbose 2>/dev/null | grep -q 'deny (incoming)'; return ;;
  esac
  local want have_n last
  want="$(pol_lines | grep -c .)"
  have_n="$(nft -a list chain inet "$NFT_TABLE" input 2>/dev/null | grep -c "comment \"$POLICY_TAG")"
  last="$(nft list chain inet "$NFT_TABLE" input 2>/dev/null | grep -v '^[[:space:]]*}' | tail -n 1)"
  [ "$want" = "$have_n" ] && printf '%s' "$last" | grep -q 'drop'
}

# --------------------------------------------------------------------------- the actions ----

policy_main() {
  local rv code out
  case "$action" in
    policy_ports)
      POLICY_JSON="{\"sshPorts\":[$(ssh_ports | while read -r p; do printf '%s,' "$(jstr "$p")"; done | sed 's/,$//')],\"listening\":[]}"
      pol_say true "" ""
      ;;
    policy_preview)
      [ -n "$P_OP" ] || fail "A preview needs an operation ID."
      pol_analyse
      POLICY_JSON="$(pol_policy_json)"
      pol_say true "" "Preview made. Nothing was changed."
      ;;
    policy_apply)
      [ -n "$P_OP" ] || fail "An apply needs an operation ID."
      pol_analyse
      if [ -n "$P_FIRST_CODE" ]; then pol_stop "$P_FIRST_CODE" "$P_FIRST_MSG Nothing was changed."; fi
      local u
      for u in ${P_UNPARSED[@]+"${P_UNPARSED[@]}"}; do
        pol_acked "$u" || pol_stop unacknowledged_rules "Some existing rules cannot be copied; acknowledge them first. Nothing was changed."
      done
      if [ "$P_VNET" = 0 ] && [ -n "$BRIDGES_JSON" ] && ! pol_acked virtual-networks; then
        pol_stop unacknowledged_rules "Virtual networks on this computer would lose DHCP and DNS. Acknowledge that first. Nothing was changed."
      fi
      if pol_replace_blocked; then pol_stop policy_exists "An earlier EasyRMM policy is in place. Take it away first. Nothing was changed."; fi
      if ! err="$(pol_load check)"; then pol_stop policy_invalid "The firewall refused the rules: $err Nothing was changed."; fi
      pol_clean
      pol_arm
      if ! err="$(pol_load install)"; then
        rv_revert_now "$P_OP" >/dev/null
        pol_stop policy_invalid "The firewall refused the rules: $err It was put back."
      fi
      # The self-check: the policy is all there, the drop is last, sshd still answers.
      if ! pol_verify; then
        rv_revert_now "$P_OP" >/dev/null
        pol_stop probe_failed "The rules read back wrong. They were put back."
      fi
      if ! pol_ssh_ok; then
        rv_revert_now "$P_OP" >/dev/null
        pol_stop probe_failed "SSH did not answer after the change. It was put back."
      fi
      pol_change_json "$P_OP" armed
      PERSISTENT=false
      pol_say true "" "The policy is on. It goes back by itself unless it is kept."
      ;;
    policy_undo)
      [ -n "$P_OP" ] || fail "An undo needs an operation ID."
      pol_present || pol_stop no_policy "This computer has no EasyRMM firewall policy to take away. Nothing was changed."
      pol_clean
      pol_arm undo
      rv_put "$P_OP" pol.undo 1
      [ "$BACKEND" != ufw ] || rv_put "$P_OP" ufw.reload 1
      if [ "$BACKEND" = iptables ]; then
        # The revert of an undo puts the policy back as it was: the whole ruleset is saved first.
        local sb
        for sb in $(pol_ipt_bins); do
          "$sb-save" >"${RV_BASE:-/var/lib/easyrmm-change}/$P_OP/runtime/ipt.save.$sb" 2>/dev/null || {
            rv_revert_now "$P_OP" >/dev/null
            pol_stop revert_unavailable "The rules could not be saved before the change, so nothing was changed."
          }
        done
      fi
      if ! err="$(pol_load remove)"; then
        rv_revert_now "$P_OP" >/dev/null
        pol_stop policy_invalid "The firewall refused the change: $err It was put back."
      fi
      if pol_present || ! pol_ssh_ok; then
        rv_revert_now "$P_OP" >/dev/null
        pol_stop probe_failed "The policy was not fully taken away. It was put back."
      fi
      pol_change_json "$P_OP" armed
      pol_say true "" "The policy is off. It comes back by itself unless this is kept."
      ;;
    policy_keep)
      [ -n "$P_OP" ] || fail "A keep needs an operation ID."
      out="$(rv_keep "$P_OP" pol_persist "$P_OP")"
      code="$(pol_rv_code "$out")"
      case "$code" in
        kept)
          pol_change_json "$P_OP" kept
          case "$(pol_rv_detail "$out")" in *persist_failed*) PERSISTENT=false; NOTE="It is kept, but could not be saved for the next start." ;; *) PERSISTENT=true ;; esac
          pol_say true "" "The change was kept."
          ;;
        already_reverted) pol_change_json "$P_OP" already_reverted; pol_say true "" "The change had already been put back." ;;
        *) pol_change_json "$P_OP" unknown; pol_say true "" "This computer has no record of that change." ;;
      esac
      ;;
    policy_revert)
      [ -n "$P_OP" ] || fail "A revert needs an operation ID."
      out="$(rv_revert_now "$P_OP")"
      code="$(pol_rv_code "$out")"
      case "$code" in
        reverted) pol_change_json "$P_OP" reverted ;;
        already_kept) pol_change_json "$P_OP" kept ;;
        revert_failed) pol_change_json "$P_OP" revert_failed ;;
        *) pol_change_json "$P_OP" unknown ;;
      esac
      pol_say true "" "The change was put back."
      ;;
    policy_status)
      [ -n "$P_OP" ] || fail "A status needs an operation ID."
      pol_change_json "$P_OP"
      pol_say true "" ""
      ;;
  esac
}
