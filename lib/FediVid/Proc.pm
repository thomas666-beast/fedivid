package FediVid::Proc;
use Mojo::Base -strict, -signatures;
use POSIX ();

use Exporter 'import';
our @EXPORT_OK = qw(run_cmd);

# Run a command without a shell, with a hard time limit.
# Returns (exit_code, combined_stdout_and_stderr). Exit 124 means timed out.
sub run_cmd ($timeout, @cmd) {
    my $out = '';
    my $pid = open my $fh, '-|';
    return (127, "fork failed: $!") unless defined $pid;

    if ($pid == 0) {
        open STDERR, '>&', \*STDOUT or POSIX::_exit(126);
        exec(@cmd) or do {
            warn "exec failed for $cmd[0]: $!\n";
            POSIX::_exit(127);
        };
    }

    my $timed_out = 0;
    my $finished  = eval {
        local $SIG{ALRM} = sub { die "timeout\n" };
        alarm $timeout;
        while (my $line = <$fh>) { $out .= $line }
        alarm 0;
        1;
    };
    unless ($finished) {
        alarm 0;
        $timed_out = 1;
        kill 'KILL', $pid;
    }

    close $fh;
    return (124, "timed out after ${timeout}s") if $timed_out;

    # A child killed by a signal has exit code 0 in $? >> 8, so check the signal bits.
    return (128 + ($? & 127), $out) if $? & 127;
    return ($? >> 8, $out);
}

1;
