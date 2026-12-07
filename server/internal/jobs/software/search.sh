#!/bin/sh
# EasyRMM package search (WP-S2), run by the EasyRMM agent as root: it asks
# this computer's own package manager, apt or dnf, which packages match a
# term, and prints ONE JSON array of at most 26 objects
# {id, name, version, publisher, summary, source} (the server keeps 25 and
# says when there were more). Arguments: the source, apt or dnf; the term.
# The term is never part of this script's text; it reaches the package
# manager as separate words after "--", so no word can be read as an option.
# Exit codes: 0 the array (possibly []), 1 the search failed or timed out,
# 2 the request or this computer cannot be searched; the text printed then
# says why.
#
# The parsers come first, so a test can run them against real output; what
# runs the search follows the marker line below.
set -eu

# json_items reads "id<TAB>version<TAB>summary" lines on standard input and
# prints the array: the first 26 distinct ids, text escaped, control
# characters dropped.
json_items() {
	LC_ALL=C awk -F '\t' -v src="$1" '
	# esc escapes one character at a time: gsub replacement strings treat
	# backslashes differently in gawk, mawk and busybox awk.
	function esc(s,   i, c, out) {
		out = ""
		for (i = 1; i <= length(s); i++) {
			c = substr(s, i, 1)
			if (c == "\\") out = out "\\\\"
			else if (c == "\"") out = out "\\\""
			else if (c < " " || c == "\177") out = out " "
			else out = out c
		}
		return out
	}
	$1 != "" && !($1 in seen) && n < 26 {
		seen[$1] = 1
		sum = $3
		for (k = 4; k <= NF; k++) sum = sum " " $k
		printf "%s{\"id\":\"%s\",\"name\":\"%s\",\"version\":\"%s\",\"publisher\":\"\",\"summary\":\"%s\",\"source\":\"%s\"}", (n ? "," : "["), esc($1), esc($1), esc($2), esc(sum), src
		n++
	}
	END { printf "%s\n", (n ? "]" : "[]") }'
}

# parse_apt turns "apt-cache search --names-only" output ("name - summary")
# into "id<TAB><TAB>summary" lines.
parse_apt() {
	LC_ALL=C awk '
	{
		i = index($0, " - ")
		if (i > 1) { id = substr($0, 1, i - 1); sum = substr($0, i + 3) }
		else if ($0 ~ /^[^ \t]+$/) { id = $0; sum = "" }
		else next
		if (id ~ /[ \t]/) next
		printf "%s\t\t%s\n", id, sum
	}'
}

# parse_apt_policy turns "apt-cache policy" output into "id<TAB>candidate".
parse_apt_policy() {
	LC_ALL=C awk '
	/^[^ \t].*:$/ { name = substr($0, 1, length($0) - 1); next }
	/^[ \t]+Candidate:/ { if (name != "" && $2 != "(none)") printf "%s\t%s\n", name, $2; name = "" }'
}

# apt_versions reads "id<TAB><TAB>summary" lines and the policy text in
# $APT_POLICY, and fills in each version.
apt_versions() {
	LC_ALL=C awk -F '\t' -v policy="$APT_POLICY" '
	BEGIN {
		m = split(policy, rows, "\n")
		for (k = 1; k <= m; k++) { split(rows[k], f, "\t"); if (f[1] != "") ver[f[1]] = f[2] }
	}
	{ printf "%s\t%s\t%s\n", $1, ver[$1], $3 }'
}

# parse_dnf turns "dnf search" output, from dnf 4 ("name.arch : summary" under
# "=== Name Matched: x ===" headers) or dnf 5 ("<space>name.arch<TAB>summary"
# under "Matched fields: ..." headers), into "id<TAB><TAB>summary" lines with
# the architecture removed.
parse_dnf() {
	LC_ALL=C awk '
	/^=+ / || /^Matched fields:/ || /^[ \t]*$/ || /^Last metadata expiration/ { next }
	{
		line = $0
		sub(/^[ \t]+/, "", line)
		i = match(line, /[ \t]/)
		if (i == 0) { id = line; rest = "" } else { id = substr(line, 1, i - 1); rest = substr(line, i + 1) }
		sub(/^[ \t]*:?[ \t]*/, "", rest)
		if (id !~ /^[A-Za-z0-9]/) next
		if (match(id, /\.(x86_64|i[3-6]86|noarch|aarch64|ppc64le|s390x|armv7hl|armhfp|riscv64|src)$/)) id = substr(id, 1, RSTART - 1)
		printf "%s\t\t%s\n", id, rest
	}'
}

# --- the search runs below this line ---

say() { printf '%s\n' "$*"; }

src=${1-}
q=${2-}
case $src in
apt | dnf) ;;
*)
	say "Unknown source: $src"
	exit 2
	;;
esac
if ! printf '%s' "$q" | LC_ALL=C grep -Eq '^[A-Za-z0-9 ._+:-]{2,64}$'; then
	say "The search term must be 2 to 64 letters, digits, spaces and . _ + : -."
	exit 2
fi
case $q in
-* | *' -'*)
	say "No word of the search term may start with a dash."
	exit 2
	;;
esac

# With no timeout program the search simply runs unbounded by this script;
# the job's own timeout still ends it.
bound() {
	secs=$1
	shift
	if command -v timeout >/dev/null 2>&1; then timeout "$secs" "$@"; else "$@"; fi
}

# The term's words, split on spaces and never expanded further.
set -f
# shellcheck disable=SC2086
set -- $q

out=$(mktemp) || exit 1
trap 'rm -f "$out"' EXIT INT TERM

case $src in
apt)
	if ! command -v apt-cache >/dev/null 2>&1; then
		say "This computer has no apt-cache, so apt cannot be searched."
		exit 2
	fi
	if ! bound 20 apt-cache search --names-only -- "$@" >"$out" 2>&1; then
		say "apt-cache search failed or took longer than 20 seconds."
		sed 's/^/  /' "$out" | head -n 5
		exit 1
	fi
	rows=$(parse_apt <"$out" | head -n 26)
	ids=$(printf '%s\n' "$rows" | cut -f1 | tr '\n' ' ')
	APT_POLICY=
	if [ -n "$rows" ]; then
		# shellcheck disable=SC2086
		APT_POLICY=$(bound 20 apt-cache policy $ids 2>/dev/null | parse_apt_policy || true)
		rows=$(printf '%s\n' "$rows" | APT_POLICY=$APT_POLICY apt_versions)
	fi
	printf '%s\n' "$rows" | json_items apt
	;;
dnf)
	mgr=dnf
	if ! command -v dnf >/dev/null 2>&1; then
		if command -v yum >/dev/null 2>&1; then
			mgr=yum
		else
			say "This computer has neither dnf nor yum, so dnf cannot be searched."
			exit 2
		fi
	fi
	if ! bound 20 "$mgr" -q search "$@" >"$out" 2>&1; then
		say "$mgr search failed or took longer than 20 seconds. The first search refreshes $mgr's metadata, so try again."
		sed 's/^/  /' "$out" | head -n 5
		exit 1
	fi
	parse_dnf <"$out" | json_items dnf
	;;
esac
