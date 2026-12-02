#!/usr/bin/env bash
# Shows the TLS certificate a server presents and fails when it has expired, expires soon, is for another name or
# does not verify.
#
# EasyRMM built-in script linux.network.tls-certificate-check. Read-only: it opens one TLS connection to the
# server and closes it again.
# Exit code 0: the certificate is in date for longer than the limit, is for the name and verifies; or openssl is
# not installed. Exit code 1: one of those is not so, or no certificate could be fetched.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

host=""
port=443
min_days=14
while [ $# -gt 0 ]; do
    case "$1" in
        --host)
            [ $# -ge 2 ] || { echo "The option --host needs a value." >&2; exit 2; }
            host="$2"
            shift 2
            ;;
        --port)
            [ $# -ge 2 ] || { echo "The option --port needs a value." >&2; exit 2; }
            port="$2"
            shift 2
            ;;
        --min-days)
            [ $# -ge 2 ] || { echo "The option --min-days needs a value." >&2; exit 2; }
            min_days="$2"
            shift 2
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
if [ -z "$host" ]; then
    echo "The option --host is required: the server whose certificate to check, such as www.example.com." >&2
    exit 2
fi
# The host goes on openssl's command line, so it may only be a host name or an address: letters, digits, dots,
# dashes and underscores, and colons for IPv6.
case "$host" in
    -* | .* | *[!A-Za-z0-9._:-]*)
        echo "The value of --host must be a host name or an address, such as www.example.com or 192.0.2.10." >&2
        exit 2
        ;;
esac
if [ "${#host}" -gt 253 ]; then
    echo "The value of --host is longer than a host name can be." >&2
    exit 2
fi
case "$port" in
    '' | *[!0-9]* | ??????*) echo "The value of --port must be a whole number from 1 to 65535." >&2; exit 2 ;;
esac
port=$((10#$port))
if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
    echo "The value of --port must be a whole number from 1 to 65535." >&2
    exit 2
fi
case "$min_days" in
    '' | *[!0-9]* | ?????*) echo "The value of --min-days must be a whole number from 0 to 3650." >&2; exit 2 ;;
esac
min_days=$((10#$min_days))
if [ "$min_days" -gt 3650 ]; then
    echo "The value of --min-days must be a whole number from 0 to 3650." >&2
    exit 2
fi

if ! command -v openssl >/dev/null 2>&1; then
    echo "Result: the certificate was not checked: openssl is not installed on this computer."
    exit 0
fi

pair() {
    printf '%-16s %s\n' "$1:" "$2"
}

# An address is connected to as it is; a name is also sent to the server (SNI), which picks the certificate by it.
kind="name"
connect_to="$host:$port"
case "$host" in
    *:*) kind="address"; connect_to="[$host]:$port" ;;
    *[!0-9.]*) ;;
    *) kind="address" ;;
esac
arguments=(s_client -connect "$connect_to")
[ "$kind" = "name" ] && arguments+=(-servername "$host")

# openssl ends when its input ends, which is at once here.
session=$(timeout 30 openssl "${arguments[@]}" </dev/null 2>&1)
code=$?
certificate=$(printf '%s\n' "$session" | sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p')

echo "== Certificate of $host port $port =="
if [ -z "$certificate" ]; then
    if [ "$code" -eq 124 ]; then
        reason="the server did not answer within 30 seconds"
    elif printf '%s\n' "$session" | grep -q -i -E 'name or service not known|temporary failure in name resolution|no address associated|getaddrinfo'; then
        reason="the name does not resolve"
    elif printf '%s\n' "$session" | grep -q -i 'connection refused'; then
        reason="the connection was refused: nothing listens on that port"
    elif printf '%s\n' "$session" | grep -q -i -E 'no route to host|network is unreachable|timed out'; then
        reason="the server cannot be reached"
    elif printf '%s\n' "$session" | grep -q -i -E 'wrong version number|unknown protocol|record layer failure|packet length too long|unexpected eof'; then
        reason="the port answers, but not with TLS"
    else
        # openssl's error lines are "number:error:code:library:function:reason:file:line:more": the reason is said.
        detail=$(printf '%s\n' "$session" | grep -i -E 'error|alert|errno' | head -n 1 | awk -F ':' '{ if ($2 == "error" && $6 != "") print $6; else print $0 }')
        reason="the TLS handshake failed${detail:+ ($detail)}"
    fi
    echo "No certificate was received."
    echo
    echo "Result: no certificate could be fetched from $host port $port: $reason."
    exit 1
fi

details=$(printf '%s\n' "$certificate" | openssl x509 -noout -nameopt RFC2253 -subject -issuer -startdate -enddate 2>/dev/null)
subject=$(printf '%s\n' "$details" | sed -n 's/^subject= *//p' | head -n 1)
issuer=$(printf '%s\n' "$details" | sed -n 's/^issuer= *//p' | head -n 1)
not_before=$(printf '%s\n' "$details" | sed -n 's/^notBefore=//p' | head -n 1)
not_after=$(printf '%s\n' "$details" | sed -n 's/^notAfter=//p' | head -n 1)
# The names the certificate is for: the line after "X509v3 Subject Alternative Name", as "DNS:a, DNS:b, IP Address:c".
names=$(printf '%s\n' "$certificate" | openssl x509 -noout -text 2>/dev/null | awk '/X509v3 Subject Alternative Name/ { getline; sub(/^ +/, ""); print; exit }' | sed 's/DNS://g; s/IP Address://g')
name_count=$(printf '%s\n' "$names" | awk -F ', ' '{ print NF }')
if [ "${name_count:-0}" -gt 12 ]; then
    names="$(printf '%s\n' "$names" | awk -F ', ' '{ for (i = 1; i <= 12; i++) printf "%s%s", (i > 1 ? ", " : ""), $i }') and $((name_count - 12)) more"
fi

now=$(date +%s)
starts=$(date -u -d "$not_before" +%s 2>/dev/null)
ends=$(date -u -d "$not_after" +%s 2>/dev/null)
if [ -z "$ends" ] || [ -z "$starts" ]; then
    echo "The certificate's dates could not be read."
    echo
    echo "Result: the certificate of $host port $port could not be read by openssl."
    exit 1
fi
until_text=$(date -u -d "@$ends" '+%Y-%m-%d %H:%M UTC')
until_day=$(date -u -d "@$ends" '+%Y-%m-%d')
if [ "$ends" -ge "$now" ]; then
    days_left=$(((ends - now) / 86400))
else
    days_left=$((-((now - ends) / 86400) - 1))
fi

# Whether it is for the name that was asked.
if [ "$kind" = "name" ]; then
    matches=$(printf '%s\n' "$certificate" | openssl x509 -noout -checkhost "$host" 2>/dev/null)
else
    matches=$(printf '%s\n' "$certificate" | openssl x509 -noout -checkip "$host" 2>/dev/null)
fi
case "$matches" in
    *"does match"*) for_name="yes" ;;
    *"NOT match"*) for_name="no" ;;
    *) for_name="not known" ;;
esac

# Whether the chain leads to an authority this computer trusts: openssl says "Verify return code: 0 (ok)".
verify=$(printf '%s\n' "$session" | sed -n 's/^ *Verify return code: *//p' | head -n 1)
verify_reason=$(printf '%s' "$verify" | sed -n 's/^[0-9]* *(\(.*\))$/\1/p')
case "$verify" in
    "0 "*) verifies="yes" ;;
    "") verifies="not known" ;;
    *) verifies="no" ;;
esac
protocol=$(printf '%s\n' "$session" | sed -n 's/^New, \([^,]*\), Cipher is .*$/\1/p' | head -n 1)

pair "Subject" "${subject:-none}"
pair "Names" "${names:-none besides the subject}"
pair "Issuer" "${issuer:-not known}"
pair "Valid from" "$(date -u -d "@$starts" '+%Y-%m-%d %H:%M UTC')"
pair "Valid until" "$until_text"
if [ "$days_left" -ge 0 ]; then
    pair "Days left" "$days_left"
else
    pair "Days left" "none: it expired $((-days_left)) days ago"
fi
pair "For this name" "$for_name"
case "$verifies" in
    yes) pair "Verifies" "yes, against the authorities this computer trusts" ;;
    no) pair "Verifies" "no: ${verify_reason:-$verify}" ;;
    *) pair "Verifies" "not known: openssl did not say" ;;
esac
[ -n "$protocol" ] && pair "Protocol" "$protocol"
echo

problems=""
problem() {
    problems="${problems:+$problems; }$1"
}
expired=0
if [ "$starts" -gt "$now" ]; then
    problem "it is not valid yet (from $(date -u -d "@$starts" '+%Y-%m-%d'))"
fi
if [ "$days_left" -lt 0 ]; then
    expired=1
    problem "it expired on $until_day"
elif [ "$days_left" -lt "$min_days" ]; then
    problem "it expires in $days_left days, on $until_day, which is sooner than the limit of $min_days days"
fi
[ "$for_name" = "no" ] && problem "it is not for the name $host"
[ "$for_name" = "not known" ] && problem "openssl could not tell whether it is for the name $host"
case "$verifies" in
    no)
        # An expired certificate also fails to verify for that reason, which is said once.
        if [ "$expired" -eq 0 ] || [ "${verify_reason#*expired}" = "$verify_reason" ]; then
            problem "it does not verify (${verify_reason:-$verify})"
        fi
        ;;
    "not known") problem "openssl did not say whether it verifies" ;;
esac

if [ -n "$problems" ]; then
    echo "Result: the certificate of $host port $port has a problem: $problems."
    exit 1
fi
echo "Result: the certificate of $host port $port is valid for $days_left more days (until $until_day), is for that name and verifies."
exit 0
