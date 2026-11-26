#!/usr/bin/perl

# THE HEADER OF A raw+size STREAM IS A CLAIM THE OTHER END NOW CHECKS.
#
# `volume_export` announces a byte count and then sends a device. For the whole
# life of the export code the count came from `volume_size_info`, which answers
# from the NAS, while the bytes came from this node's multipath map — two numbers
# that agree only once the map has caught up with a resize. A map that has not is
# this project's own failure, not a hypothetical: `multipathd resize map` exits 0
# on a map it left alone (bug 8, R-27).
#
# Proxmox VE 9.2 tolerated the disagreement. 9.3's `import_raw_stream` counts the
# bytes and dies in either direction, so a mismatch arrives as a complaint about
# the stream on the DESTINATION storage, naming neither the map nor the resize.
#
# The other half is the same mechanism pointing the other way: `dd` treats ANY
# end of its input as success, so a migration stream cut off halfway was written
# as far as it got and then reported as a finished import.
#
# Both are assertions about which ARGUMENTS the code passes, so this file strips
# comments and POD but KEEPS string literals — the opposite choice from
# t/07-imports.t, which asks what names the code mentions and therefore has to
# blank the strings. Deciding what the rule is asking before choosing what to
# substitute is the lesson; it is not the same answer every time.
#
# Reads the source, so it runs with no Proxmox VE present.

use strict;
use warnings;
use Test::More;
use lib 'lib';

my $PLUGIN = 'lib/PVE/Storage/Custom/SynologySANPlugin.pm';

my $src = do {
    open(my $fh, '<', $PLUGIN) or BAIL_OUT("cannot read $PLUGIN");
    local $/; <$fh>;
};

# POD, heredoc bodies and comments go; string literals stay.
sub code_only {
    my ($s) = @_;
    $s =~ s/^=\w+.*?^=cut\s*$//gms;
    $s =~ s/<<"?'?(\w+)"?'?;.*?^\1$//gms;

    my @out;
    for my $line (split /\n/, $s) {
        my ($clean, $q) = ('', '');
        my @c = split //, $line;
        for my $i (0 .. $#c) {
            my $ch = $c[$i];
            my $prev = $i ? $c[$i - 1] : '';
            if ($q) {
                $q = '' if $ch eq $q && $prev ne '\\';
            } elsif ($ch eq '"' || $ch eq "'") {
                $q = $ch;
            } elsif ($ch eq '#') {
                last;
            }
            $clean .= $ch;
        }
        push @out, $clean;
    }
    return join "\n", @out;
}

my $code = code_only($src);

# A sub's body, from its own `sub name {` to the next line-start `}`.
sub body_of {
    my ($name) = @_;
    my ($b) = $code =~ /^sub \Q$name\E \{\n(.*?)^\}/ms;
    return $b;
}

# --- the API version, and the note that pointed at the wrong one ------------

my ($max) = $code =~ /^use constant APIVERSION_MAX => (\d+);/m;
my ($min) = $code =~ /^use constant APIVERSION_MIN => (\d+);/m;
is($min, '10', 'APIVERSION_MIN is 10');
is($max, '17', 'APIVERSION_MAX is 17 — 15 and 16 ask nothing of this plugin,'
             . ' and 17 accepts `images` from parse_volname');

# v17's own condition: a plugin whose api() also reports older versions must not
# set this. api() returns min(MAX, node APIVER) floored at MIN, so it does.
my $plugindata = body_of('plugindata') // '';
ok($plugindata !~ /isolate-properties/,
   'plugindata does NOT declare isolate-properties: api() reports whatever the'
 . ' node runs, down to 10, and v17 allows it only for a plugin that does not');

# --- volume_export: the header must describe the stream --------------------

my $export = body_of('volume_export');
ok($export, 'volume_export is where it is expected');

ok($export =~ /map_size_bytes/,
   'volume_export asks the NODE how big the disk is, with map_size_bytes');

ok($export !~ /volume_size_info/,
   'and NOT volume_size_info, which answers from the NAS — dd sends the'
 . ' device, so the NAS size is the wrong number to put in the header');

ok($export =~ /write_common_header\(\$fh, \$have\)/,
   'the header carries the size that was read from the map');

ok($export =~ /if !defined \$have/,
   'an unreadable map size is refused rather than treated as agreement —'
 . ' map_size_bytes is 1/0/undef and undef never means "it agrees"');

ok($export =~ /\$have != \$nas_size/,
   'and a map that disagrees with the NAS is refused here, where both numbers'
 . ' are in hand, rather than on the destination storage');

ok($export !~ /\$class->path\(/,
   'volume_export does not call path(): it needs the WWID as well, and path()'
 . ' would be a second DSM session for a LUN it has already looked up');

# --- volume_import: a stream that stopped early is not an import -----------

my $import = body_of('volume_import');
ok($import, 'volume_import is where it is expected');

my ($write_dd) = $import =~ /(run_command\(\[ 'dd', "of=.*?\n)/s;
ok($write_dd, 'the writing dd is where it is expected');
ok($write_dd !~ /status=none/,
   "the writing dd does not pass status=none: its summary is the only place"
 . " the byte count comes from");

ok($import =~ /local \$ENV\{LC_ALL\} = 'C'/,
   'and it is read under LC_ALL=C — coreutils ships translations, and this is'
 . ' one of the few commands that does not go through the command runner');

ok($import =~ /\$copied < \$size/ && $import =~ /die /,
   'a stream that ended early dies, so the cleanup frees the half-written disk');
ok($import =~ /\$copied > \$size/,
   'and so does one longer than its header announced');
ok($import =~ /if \(!defined \$copied\)/,
   'a count that could not be read warns instead of passing silently');

done_testing();
