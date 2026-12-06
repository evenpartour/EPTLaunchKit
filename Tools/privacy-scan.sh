#!/usr/bin/env bash
# Privacy scan: looks through the repository's files for personal data that must never be
# committed (see "Personal data" in CONTRIBUTING.md) and prints where it found any, with the fix.
#
#   Tools/privacy-scan.sh            scan every tracked file, plus new files not yet committed
#   Tools/privacy-scan.sh FILE...    scan only these files
#
# It fails on:
#   - IPv4 addresses, except 127.0.0.1, 0.0.0.0 and the documentation ranges 192.0.2.x,
#     198.51.100.x and 203.0.113.x (private home-network addresses are the usual culprit);
#   - MAC addresses, except the documentation range 00:00:5E:00:53:xx;
#   - email addresses, except at example.com/.org/.net, "noreply" addresses, and the lines that
#     credit ironsight's author;
#   - a Wi-Fi network name or password written into code or fixtures (a key such as ssid,
#     wifiName, password, passphrase or psk, set with = or : to a quoted value), unless the value
#     is plainly made up (contains TEST, FAKE or EXAMPLE).
#
# Needs only bash, git and perl (all preinstalled on macOS and GitHub's runners).

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

if [ "$#" -gt 0 ]; then
    files=("$@")
else
    files=()
    while IFS= read -r -d '' f; do
        files+=("$f")
    done < <(git ls-files -z --cached --others --exclude-standard)
fi

perl -e '
use strict;
use warnings;

my $found = 0;

sub report {
    my ($file, $line, $what, $fix) = @_;
    print "$file:$line: $what\n    Fix: $fix\n";
    $found++;
}

my $ip_fix = "use 127.0.0.1 for this machine, or an address from the documentation range "
    . "192.0.2.1 to 192.0.2.254 for a made-up device (as the README does).";
my $mac_fix = "replace it with a made-up address from the documentation range, such as "
    . "00:00:5E:00:53:01, or remove it.";
my $email_fix = "remove it, or use a made-up address at example.com (such as golfer\@example.com).";
my $wifi_fix = "never commit a real network name or password. Use an obviously made-up value "
    . "containing TEST, FAKE or EXAMPLE (such as \"TEST-WIFI\"), or remove it.";

FILE: for my $file (@ARGV) {
    next FILE unless -f $file;
    next FILE if -B $file;    # skip binary files (images and the like)
    open(my $fh, "<", $file) or next FILE;
    while (my $text = <$fh>) {
        my $n = $.;

        # IPv4: four dot-separated numbers, not part of a longer dotted run (a version string).
        while ($text =~ /(?<![\d.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![\d.]*\d)/g) {
            my @o = ($1, $2, $3, $4);
            next if grep { $_ > 255 } @o;
            my $ip = join(".", @o);
            next if $ip eq "127.0.0.1" || $ip eq "0.0.0.0";
            next if "$o[0].$o[1].$o[2]" =~ /^(192\.0\.2|198\.51\.100|203\.0\.113)$/;
            my $private = $o[0] == 10
                || ($o[0] == 172 && $o[1] >= 16 && $o[1] <= 31)
                || ($o[0] == 192 && $o[1] == 168);
            report($file, $n,
                $private ? "private network address $ip (looks like a real home or device network)"
                         : "IP address $ip",
                $ip_fix);
        }

        # MAC addresses: six hex pairs separated by colons or dashes.
        while ($text =~ /(?<![0-9A-Fa-f:-])((?:[0-9A-Fa-f]{2}([:-]))(?:[0-9A-Fa-f]{2}\2){4}[0-9A-Fa-f]{2})(?![0-9A-Fa-f:-])/g) {
            my $mac = $1;
            next if $mac =~ /^00[:-]00[:-]5E[:-]00[:-]53[:-]/i;
            report($file, $n, "MAC address $mac", $mac_fix);
        }

        # Email addresses. Lines crediting ironsight'"'"'s author (Eric Thill) may carry his.
        my $credit = $text =~ /Eric Thill/;
        while (!$credit && $text =~ /([A-Za-z0-9._%+-]+)\@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,})/g) {
            my ($local, $domain) = ($1, $2);
            next if $domain =~ /(^|\.)example\.(com|org|net)$/i;
            next if "$local\@$domain" =~ /noreply/i;
            report($file, $n, "email address $local\@$domain", $email_fix);
        }

        # Wi-Fi names and passwords assigned in code or fixtures: a key such as ssid, wifiName,
        # password, passphrase or psk, then = or :, then a non-empty quoted value.
        if ($text =~ /\b["'"'"']?(\w*(?:ssid|wifi_?name|password|passphrase|psk)\w*)["'"'"']?\s*[:=]\s*["'"'"']([^"'"'"']+)["'"'"']/i) {
            my ($key, $value) = ($1, $2);
            report($file, $n, "Wi-Fi name or password in \"$key\"", $wifi_fix)
                unless $value =~ /TEST|FAKE|EXAMPLE/i;
        }
    }
    close($fh);
}

if ($found) {
    print "\nPrivacy scan: $found problem(s) found. Fix each line above, commit, and push again.\n";
    print "If one is a false alarm, say so in your pull request and a maintainer will help.\n";
    exit 1;
}
print "Privacy scan: no personal data found.\n";
' "${files[@]}"
