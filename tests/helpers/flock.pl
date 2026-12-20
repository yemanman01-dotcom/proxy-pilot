#!/usr/bin/perl
# macOS test adapter only. Uses real kernel flock on the inherited descriptor.
use strict;
use warnings;
use Fcntl qw(LOCK_EX LOCK_NB);
my $fd = $ARGV[-1];
open(my $handle, '+<&=' . $fd) or exit 2;
flock($handle, LOCK_EX | LOCK_NB) or exit 1;
exit 0;
