use strict;
use warnings;
use Errno qw(EPIPE);
use IO::Handle;

my ($mode, $directory) = @ARGV;
STDOUT->autoflush(1);
STDERR->autoflush(1);
alarm 30;

sub record {
    my ($name, $value) = @_;
    open my $file, '>', "$directory/$name.tmp" or die $!;
    print {$file} "$value\n" or die $!;
    close $file or die $!;
    rename "$directory/$name.tmp", "$directory/$name" or die $!;
}

record('server', $$);
if ($mode eq 'escaped' || $mode eq 'host') {
    my $helper = fork();
    defined $helper or die $!;
    if ($helper == 0) {
        alarm 30;
        open STDIN, '<', '/dev/null' or die $!;
        if ($mode eq 'escaped') {
            defined setpgrp(0, 0) or die $!;
            $SIG{PIPE} = 'IGNORE';
            $SIG{USR1} = sub {
                my $stdout_closed = !defined(syswrite(STDOUT, "probe\n")) && $! == EPIPE;
                my $stderr_closed = !defined(syswrite(STDERR, "probe\n")) && $! == EPIPE;
                record('pipes', "$stdout_closed,$stderr_closed");
            };
        } else {
            $SIG{TERM} = sub { record('term', $$); exit 0 };
        }
        print STDERR "helper $$\n";
        if ($mode eq 'host') {
            open STDOUT, '>', '/dev/null' or die $!;
            open STDERR, '>', '/dev/null' or die $!;
        }
        while (1) { sleep 1 }
    }
    record('helper', $helper);
}

if ($mode eq 'host') {
    while (1) { sleep 1 }
}
if ($mode eq 'stubborn') {
    $SIG{TERM} = 'IGNORE';
}

<STDIN>; # initialize
my $response = '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"mc1","version":"1"}}}' . "\n";
# Queue the incomplete frame with the response so close can report it once.
$response .= '{"jsonrpc":' if $mode eq 'escaped';
defined syswrite(STDOUT, $response) or die $!;
while (<STDIN>) {}
if ($mode eq 'stubborn') {
    while (1) { sleep 1 }
}
record('eof', $$);
