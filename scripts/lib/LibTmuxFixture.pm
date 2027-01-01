package LibTmuxFixture;
use v5.44;
use File::Temp qw(tempdir);
use File::Path qw(remove_tree);
use LibTmux::Server;
use Errno qw(ECHILD EINTR);
use POSIX qw(WNOHANG);

sub _children ($pid) {
    open my $in, '<', "/proc/$pid/task/$pid/children" or return ();
    my $line = do { local $/; <$in> };
    close $in;
    return grep { length } split /\s+/, $line;
}

sub _stamp ($pid) {
    open my $in, '<', "/proc/$pid/stat" or return undef;
    my $line = do { local $/; <$in> };
    close $in;
    return undef unless $line =~ /\A[0-9]+ \(.*\) (.*)\z/s;
    my @fields = split /\s+/, $1;
    return $fields[19];
}

sub _tree ($pid, $owned, $order) {
    return if exists $owned->{$pid};
    my $stamp = _stamp($pid);
    return unless defined $stamp;
    $owned->{$pid} = $stamp;
    push @$order, $pid;
    _tree($_, $owned, $order) for _children($pid);
}

sub test_tmux ($class = undef) {
    my $configured = $ENV{LIBTMUX_TEST_TMUX};
    return defined($configured) && $configured =~ /\S/ ? $configured : 'tmux';
}

# Perl code for a test program to run after its last output and before it
# exits. tmux can drop what a program wrote just before it exited, on every
# release that runs a program. It answers a cursor position query only
# after it has drawn everything written before the query, so the program
# outlives its output.
# The code holds no single quote, so a shell script can quote it.
sub drawn_code ($class = undef) {
    return join ' ', '{', 'use POSIX ();', 'STDOUT->flush;',
        'my $tty = POSIX::Termios->new;',
        '$tty->getattr(0);',
        '$tty->setlflag($tty->getlflag & ~(POSIX::ECHO | POSIX::ICANON));',
        '$tty->setcc(POSIX::VMIN, 1);',
        '$tty->setcc(POSIX::VTIME, 0);',
        '$tty->setattr(0, POSIX::TCSANOW);',
        'syswrite STDOUT, "\e[6n";',
        'my $byte = "";',
        '1 while sysread(STDIN, $byte, 1) && $byte ne "R";', '}';
}

# The same wait as a command, for a shell program to run as "$@".
sub drawn ($class = undef) { ($^X, '-e', drawn_code()) }

# Every program method with arguments for a test of a daemon that must refuse
# them. The handle names the pane the daemon already has, so a method that is
# not refused signals or removes that pane.
sub program_calls ($class, $server) {
    my @pane = split /\t/,
        $server->cmd('display-message', '-p',
        "#{socket_path}\t#{pid}/#{start_time}\t#{pane_id}")->stdout =~
        s/\n\z//r;
    my $handle = LibTmux::Program->_new(
        server_id  => $pane[0],
        generation => $pane[1],
        pane_id    => $pane[2],
        own        => '#{==:1,1}'
    );
    my @program = (command => ['/bin/sh', '-c', 'exit 7']);
    my @handle  = (program => $handle);
    return (
        start_program     => [@program],
        run_program       => [@program, timeout => 10],
        poll_program      => [@handle],
        wait_program      => [@handle, timeout => 1],
        capture_program   => [@handle],
        terminate_program => [@handle],
        close_program     => [@handle]
    );
}

# A program that waits for a pipe, prints more than a pipe of the kernel holds
# and exits with 7; a pipe-pane command that starts to read five seconds after
# that, and one that never reads; and the number of rows in the log once all is
# read. Each wait of a shell here gives up after half a minute or so.
use constant PIPED_ROWS => 20_000;

sub _until ($file) {
    return "i=0; until test -e '$file' || test \$((i += 1)) -gt 600; "
        . 'do sleep 0.05; done; ';
}

sub piped_program ($class, $log) {
    my $rows = PIPED_ROWS;
    return [
        '/bin/sh', '-c',
        _until("$log.open") . "seq 1 $rows; : > '$log.end'; exit 7"
    ];
}

sub late_reader ($class, $log) {
    return
          ": > '$log.open'; "
        . _until("$log.end")
        . "sleep 5; cat >> '$log'; : > '$log.read'";
}

sub no_reader ($class, $log) { ": > '$log.open'; exec sleep 30" }

# Start the program with a pipe that nobody reads, and return it as it ends.
sub unread ($class, $server, $log) {
    my $program =
        $server->start_program(command => $class->piped_program($log));
    $server->cmd('pipe-pane', '-t', $program->pane_id, $class->no_reader($log));
    for (1 .. 600) {
        last if -e "$log.end";
        select undef, undef, undef, 0.05;
    }
    return $program;
}

sub logged ($class, $log) {
    for (1 .. 600) {
        last if -e "$log.read";
        select undef, undef, undef, 0.05;
    }
    return 'the reader did not end' unless -e "$log.read";
    open my $in, '<', $log or die "$log: $!\n";
    return scalar(() = <$in>);
}

# Run code, and return whether its waits say that they have a limit. Without
# one a wait gives up on a pipe after a time.
sub limited ($class, $code) {
    my $settled = \&LibTmux::Program::_settled;
    my %said;
    no warnings 'redefine';
    local *LibTmux::Program::_settled = sub ($row, $since, $limited) {
        $said{$limited ? 'limited' : 'unlimited'} = true;
        return $settled->($row, $since, $limited);
    };
    $code->();
    return join ' ', sort keys %said;
}

# Put a readlink of our own before the others in the PATH of the jobs tmux runs.
# It runs the shell code given and says when it starts and ends. Return code
# that waits for either, and whether it came.
sub job_readlink ($class, $server, $root, $code) {
    my $path = "$root/jobs";
    mkdir $path;
    open my $script, '>', "$path/readlink" or die "readlink: $!\n";
    print {$script} "#!/bin/sh\n: > '$path/starts'\n$code\n: > '$path/ends'\n";
    close $script;
    chmod 0755, "$path/readlink" or die "readlink: $!\n";
    $server->cmd(
        'set-environment', '-g',
        'PATH',            "$path:/usr/local/bin:/usr/bin:/bin"
    );
    return sub ($what, $pause = sub { select undef, undef, undef, 0.01 }) {
        for (1 .. 500) {
            return !!unlink "$path/$what" if -e "$path/$what";
            $pause->();
        }
        return false;
    };
}

# Run Perl code in a process group of its own. Once ready, interrupt the group
# again and again, as Ctrl-C in a terminal does, and return whether the process
# then ended by itself.
sub interrupted ($class, $ready, $code, @args) {
    my $pid = fork;
    die "fork: $!" unless defined $pid;
    if (!$pid) {
        setpgrp 0, 0;
        open STDERR, '>', '/dev/null';
        my @command =
            ($^X, (map { "-I$_" } grep { !ref } @INC), '-e', $code, @args);
        exec {$^X} @command or POSIX::_exit(127);
    }
    my $began;
    for (1 .. 15_000) {
        $began ||= $ready->();
        kill INT => -$pid if $began;
        return true if waitpid($pid, WNOHANG) == $pid;
        select undef, undef, undef, 0.001;
    }
    kill KILL => -$pid;
    waitpid $pid, 0;
    return false;
}

sub run ($class, $code, %args) {
    my %allowed = map { $_ => true } qw(executable timeout max_output env);
    die 'fixture selectors/configuration cannot be overridden'
        if grep { !$allowed{$_} } keys %args;
    my $tmux     = $class->test_tmux;
    my %baseline = map { $_ => true } _children($$);
    my $root = tempdir('libtmux-perl-fixture-XXXX', TMPDIR => 1, CLEANUP => 0);
    delete local @ENV{qw(TMUX TMUX_PANE LIBTMUX_SOCKET LIBTMUX_SOCKET_PATH)};
    my $server = LibTmuxFixture::Server->new(
        socket_path => "$root/s",
        config_file => '/dev/null',
        executable  => $tmux,
        timeout     => 0.8,
        %args
    );
    my ($result, $failure);
    local $SIG{TERM} = sub { die 'fixture interrupted by TERM' };
    local $SIG{INT}  = sub { die 'fixture interrupted by INT' };
    try { $result = $code->($server, $root) } catch ($error) {
        $failure = $error
    }
    my @cleanup_errors;
    {
        local $SIG{TERM} = 'IGNORE';
        local $SIG{INT}  = 'IGNORE';
        try {
            my (%owned, @order);
            my $pid = $server->{fixture_pid};
            if (!$pid && -S "$root/s") {
                try {
                    $pid = 0 +
                        $server->cmd('display-message', '-p', '#{pid}')->stdout
                }
                catch ($error) {
                    push @cleanup_errors, $error
                        unless ref($error)
                        && $error->isa('LibTmux::X::NoServer')
                }
            }
            _tree($pid, \%owned, \@order) if $pid;
            if (-S "$root/s") {
                try { $server->kill_server }
                catch ($error) {
                    push @cleanup_errors, $error
                        unless ref($error)
                        && $error->isa('LibTmux::X::NoServer')
                }
            }

       # This author fixture runs in an isolated test process. Preserve children
       # that existed before its scope, including nested/borrowed fixtures.
            _tree($_, \%owned, \@order)
                for grep { !$baseline{$_} } _children($$);
            for my $child (@order) {
                my $stamp = _stamp($child);
                kill 'KILL', $child
                    if defined($stamp) && $stamp eq $owned{$child};
            }
            local $SIG{ALRM} = sub { die 'owned fixture child did not exit' };
            alarm 1;
            for my $child (@order) {
                my $waited;
                do { $waited = waitpid($child, 0) }
                    while ($waited < 0 && $! == EINTR);
                my $wait_error = 0 + $!;
                my $stamp      = _stamp($child);
                die 'owned fixture process remained after teardown'
                    if defined($stamp) && $stamp eq $owned{$child};
                die 'fixture child exit was not observed'
                    if $waited < 0 && $wait_error != ECHILD;
            }
            alarm 0;
        }
        catch ($error) { alarm 0; push @cleanup_errors, $error }
    }
    try {
        my $errors;
        remove_tree($root, {error => \$errors});
        for my $entry (@$errors) {
            push @cleanup_errors,
                map { "remove fixture $_: $entry->{$_}" } sort keys %$entry;
        }
    }
    catch ($error) { push @cleanup_errors, $error }
    $failure = shift @cleanup_errors
        if !defined($failure) && @cleanup_errors;
    if (defined $failure) {
        my $reported = $failure;
        if (ref($failure) && $failure isa LibTmux::X::Creation) {
            my $cause = $failure->cause;
            warn "fixture acquisition cause: $cause\n" if defined $cause;
            $reported = $cause                         if defined $cause;
        }
        if (ref($reported) && $reported isa LibTmux::X) {
            if (my $result = $reported->result) {
                my $dispatched     = $reported->dispatched;
                my $dispatch_state = 'unknown';
                $dispatch_state = $dispatched ? 'yes' : 'no'
                    if defined $dispatched;
                warn 'fixture process outcome: dispatched='
                    . $dispatch_state
                    . ' raw_status='
                    . ($result->raw_status // 'unknown')
                    . ' stdout_bytes='
                    . length($result->stdout // '')
                    . ' stderr_bytes='
                    . length($result->stderr // '') . "\n";
            }
        }
        warn "fixture cleanup also failed: $_" for @cleanup_errors;
        die $failure;
    }
    return $result;
}

package LibTmuxFixture::Server;
use parent 'LibTmux::Server';

sub new_session ($self, %args) {
    my $session = $self->SUPER::new_session(%args);
    $self->{fixture_pid} =
        0 + $self->cmd('display-message', '-p', '#{pid}')->stdout
        unless $self->{fixture_pid};
    return $session;
}
1;
