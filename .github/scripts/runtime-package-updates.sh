#!/usr/bin/env bash
# Lists the Debian packages of the running server that apt can upgrade, one
# "<package> <installed> -> <candidate>" per line. Runs as root inside the
# published image. The rebuild releases when it prints anything.
#
# The running server is slapd and its backend and overlay modules, with the
# libraries they link. cn=config decides at runtime which modules load, so all
# of them count. The Symas packages do not: the Dockerfile pins their version
# and Renovate moves it, so a rebuild would not install a newer one.
# Tools such as the ldap* clients or openssl do not serve requests.
set -euo pipefail

binaries=(/opt/symas/lib/slapd /opt/symas/lib/openldap/*.so)
if [[ ! -e ${binaries[1]} ]]; then
    echo "No slapd modules found" >&2
    exit 1
fi

# ldd lists every library a binary loads, directly or through another one.
# A binary that ldd cannot read fails the check: a gap must not look like "no updates".
linked=""
for binary in "${binaries[@]}"; do
    if [[ ! -f $binary ]] || ! out=$(ldd "$binary"); then
        echo "Cannot list the libraries of $binary" >&2
        exit 1
    fi
    linked+="$out"$'\n'
done
mapfile -t libraries < <(awk '$2 == "=>" && $3 ~ /^\// { print $3 }' <<< "$linked" | sort -u)

# dpkg knows a file by the path it installed. Since the merged /usr, a library
# found under /lib may be known under /usr/lib only, so ask for both.
owner() {
    dpkg -S "$1" 2> /dev/null || dpkg -S "$(readlink -f "$1")"
}
packages=$(for file in "${binaries[@]}" "${libraries[@]}"; do
    owner "$file"
done | cut -d: -f1 | grep -v '^symas-' | sort -u)
echo "Packages of the running server: $(echo "$packages" | paste -sd' ' -)" >&2

# A failed download must fail the check, not look like "no updates".
apt-get update -qq --error-on=any > /dev/null
# The simulation installs nothing. It follows the full-upgrade of the Dockerfile.
# "Inst <package> [<installed>] (<candidate> ...)".
apt-get -s dist-upgrade |
    awk 'NR == FNR { watched[$1] = 1; next }
        $1 == "Inst" && ($2 in watched) && $3 ~ /^\[/ {
            gsub(/[][()]/, "")
            print $2, $3, "->", $4
        }' <(echo "$packages") -
