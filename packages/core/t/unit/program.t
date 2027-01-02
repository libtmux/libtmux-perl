use v5.44;
use Test2::V1;
use Scalar::Util qw(blessed);
use Errno        qw(EPERM ESRCH);
use POSIX        ();

# Every signal the library sends is recorded, and only one to this process is
# delivered, so a guard that fails here cannot signal anything else.
my (@kills, $kill_fails);

BEGIN {
    *CORE::GLOBAL::kill = sub ($signal, @pids) {
        push @kills, [$signal, @pids];
        if ($kill_fails) { $! = $kill_fails; return 0 }
        return CORE::kill($signal, grep { $_ == $$ } @pids);
    };
}
use LibTmux::Server;
use LibTmux::Program;
use LibTmux::Schema;

delete @ENV{qw(TMUX TMUX_PANE LIBTMUX_SOCKET LIBTMUX_SOCKET_PATH)};

my $server = LibTmux::Server->new(
    executable  => '/missing-libtmux-test',
    socket_name => 'fake'
);

# The tmux commands of one call, whose arguments follow the socket and -u.
sub commands ($argv) {
    return ['-V'] if $argv->[-1] eq '-V';
    my @commands = ([]);
    for my $word ($argv->@[4 .. $#$argv]) {
        if ($word eq ';') { push @commands, [] }
        else              { push $commands[-1]->@*, $word }
    }
    return @commands;
}

# What tmux prints for one command: a row for a format, by field name, and what
# follows a job that finds the PID namespace it is asked for. The field that tells a program by its command is called own.
sub row ($command, %value) {
    if ($command->[0] eq 'if-shell' && $command->[1] ne '-F') {
        my ($print) = $command->[2] =~ /\Adisplay-message -p (\S+)\z/;
        return $command->[1] =~ / = '\Q$value{job}\E'\z/ ? "$print\n" : '';
    }
    $value{pane_start_command} = "sh $command->[-1]";
    my ($format) = grep { /#\{s/ } @$command;
    return '' unless defined $format && $command->[0] ne 'if-shell';
    my @names;
    push @names, $1 // 'own'
        while $format =~ /\|:(\@?[a-z_]+)\}|#\{(?:==|m):/g;
    return join("\t", map { $value{$_} // '' } @names) . "\n";
}

sub result (%fields) {
    return bless {
        stdout     => '',
        stderr     => '',
        exit_code  => 0,
        signal     => 0,
        raw_status => 0,
        %fields
        },
        'LibTmux::CommandResult';
}

# A fake tmux: the executable reports one release and the daemon another, or
# no daemon answers. Every tmux command it is asked to run is recorded. It
# refuses the guard of the first calls that have one.
sub start ($binary, $daemon, %args) {
    my $refusals = delete $args{refusals} // 0;
    my %value    = (
        socket_path => '/owned',
        pid         => 123,
        start_time  => 456,
        version     => $daemon // $binary,
        session_id  => '$0',
        window_id   => '@0',
        pane_id     => '%0',
        pane_pid    => 789,
        pane_tty    => '/dev/pts/1',
        own         => 1
    );
    $value{'@libtmux_program'} = delete $args{receipt} // '790 true .';
    my (@sent, $value, $error);
    my $fake = LibTmux::Server->new(
        executable  => '/missing-libtmux-test',
        socket_name => 'fake'
    );
    $fake->operation('start_program', command => ['true'], %args)->run(
        sub ($request, $done, $fail) {
            my @commands = commands($request->{argv});
            push @sent, map { $_->[0] } @commands;
            my $first = $commands[0][0];
            if ($first eq '-V') {
                $done->(result(stdout => "tmux $binary\n"));
            }
            elsif ($first eq 'display-message' && !defined $daemon) {
                $done->(
                    result(
                        stderr     => "no server running on /owned\n",
                        exit_code  => 1,
                        raw_status => 256
                    )
                );
            }
            elsif ($first eq 'if-shell' && $refusals-- > 0) {
                $done->(
                    result(
                        stderr     => "unknown command: libtmux-refused\n",
                        exit_code  => 1,
                        raw_status => 256
                    )
                );
            }
            else {
                $done->(
                    result(
                        stdout => join '',
                        map { row($_, %value) } @commands
                    )
                );
            }
            return sub { };
        },
        sub ($result) { $value = $result },
        sub ($caught) { $error = $caught }
    );
    return {sent => \@sent, value => $value, error => $error};
}

sub refused ($attempt, $sent, $label) {
    T2->ok(
        blessed($attempt->{error})
            && $attempt->{error}->isa('LibTmux::X::Unsupported'),
        "$label: LibTmux::X::Unsupported"
    ) or T2->diag($attempt->{error} // 'no error');
    T2->is($attempt->{sent}, $sent,
        "$label: nothing is created (@{$attempt->{sent}})");
}

sub failure ($code, $type, $label) {
    my $caught;
    try { $code->() } catch ($e) {
        $caught = $e
    }
    T2->ok(blessed($caught) && $caught->isa("LibTmux::X::$type"), $label);
}

my $supported = start('3.8', '3.7');
T2->ok($supported->{value} isa LibTmux::Program,
    'a daemon at the first release that runs programs starts one');
my @started = (
    '-V',              'display-message',
    'if-shell',        'new-session',
    'display-message', 'if-shell',
    'set-option',      'set-option',
    'clear-history',   'respawn-pane',
    'set-option',      'if-shell',
    'if-shell',        'display-message'
);
T2->is($supported->{sent}, \@started,
    'retention is set on the placeholder before the program replaces it');
T2->is(
    start('3.8', '3.7', refusals => 1)->{sent},
    [@started[0 .. 3], @started[1 .. $#started]],
    'a refused call is sent again after another read'
);
my $never = start('3.8', '3.7', refusals => 99);
T2->ok(blessed($never->{error}) && $never->{error}->isa('LibTmux::X::Codec'),
    'a call that tmux keeps refusing fails')
    or T2->diag($never->{error} // 'no error');

for my $receipt ('-1 true .', '0 true .', '12x true .', ' true .', '790 tr') {
    my $error = start('3.8', '3.7', receipt => $receipt)->{error};
    T2->ok(
        blessed($error) && $error->isa('LibTmux::X::Codec'),
        "a start refuses '$receipt' as the record of its program"
    ) or T2->diag($error // 'no error');
}
T2->is(start('3.8', undef)->{sent}[2],
    'new-session', 'with no daemon the checked executable starts one');

my $older = start('3.8', '3.6b');
refused($older, ['-V', 'display-message'], 'daemon 3.6b under executable 3.8');
T2->like(
    $older->{error}->message,
    qr/\Aprogram-owned needs tmux 3\.7 or newer; found 3\.6b\z/,
    'the refusal names the capability and the release it starts at'
);
refused(
    start('3.8', '3.3a', session => '$1'),
    ['-V', 'display-message'],
    'daemon 3.3a with a session target'
);
refused(
    start('3.6b', undef),
    ['-V', 'display-message'],
    'no daemon and executable 3.6b'
);
refused(start('3.2a', '3.8'), ['-V'], 'executable 3.2a');
{
    my $entry = LibTmux::Schema->catalog->{capabilities}{program_owned};
    local $entry->{since} = '3.9';
    my $attempt = start('3.8', '3.8');
    refused(
        $attempt,
        ['-V', 'display-message'],
        'registry since 3.9 against daemon 3.8'
    );
    T2->like(
        $attempt->{error}->message,
        qr/\Aprogram-owned needs tmux 3\.9 or newer; found 3\.8\z/,
        'the refusal names the capability ID and release from the registry'
    );
    refused(
        start('3.8', undef),
        ['-V', 'display-message'],
        'registry since 3.9 with no daemon and executable 3.8'
    );
}

failure(sub { $server->start_program(command => []) },
    'InvalidArgument', 'an empty argv is refused before I/O');
failure(sub { $server->start_program(command => ['a'], shell_command => 'a') },
    'InvalidArgument', 'a shell command string is not accepted');
failure(
    sub {
        $server->start_program(command => ['a'], session => '$1', width => 9);
    },
    'InvalidArgument',
    'geometry with an existing session is refused before I/O'
);
for my $argv (['a=b'], ['-']) {
    failure(sub { $server->start_program(command => $argv) },
        'InvalidArgument', "env would not run '$argv->[0]' as a program");
}
failure(sub { $server->run_program(command => ['a'], lines => 0) },
    'InvalidArgument', 'run_program checks its bounds before it starts');
failure(sub { $server->wait_program(program => '%1') },
    'InvalidArgument', 'a pane ID is not a program handle');

sub handle (%process) {
    return LibTmux::Program->_new(
        server_id  => '/owned',
        generation => '123/456',
        pane_id    => '%0',
        own        => '#{==:own,own}',
        process    => {
            id      => $$,
            started => LibTmux::Program::_process($$)->{started},
            %process
        }
    );
}
my $handle = handle();
failure(
    sub { $server->terminate_program(program => $handle, signal => 'NOPE') },
    'InvalidArgument', 'an unknown signal name is refused before I/O');

# A fake daemon of one release answers each program read about the handle.
# The program is this process, so a delivered signal is counted here. The
# daemon says it runs in the same PID namespace unless told otherwise.
sub handled ($name, $daemon, %pane) {
    my %value = (
        socket_path      => '/owned',
        pid              => 123,
        start_time       => 456,
        version          => $daemon,
        pane_id          => '%0',
        pane_pid         => $pane{pid}    // $$,
        pane_tty         => $pane{tty}    // '/dev/pts/1',
        own              => $pane{own}    // 1,
        job              => $pane{job}    // readlink('/proc/self/ns/pid'),
        pane_dead        => $pane{dead}   // '0',
        pane_dead_status => $pane{status} // ''
    );
    @kills = ();
    my $delivered = 0;
    local $SIG{CONT} = sub { $delivered++ };
    my (@sent, $guard, $value, $error);
    my %signal = $name eq 'terminate_program' ? (signal => 'CONT') : ();
    $server->operation($name, program => $pane{program} // handle(), %signal)
        ->run(
        sub ($request, $done, $fail) {
            my @commands = commands($request->{argv});

            # The executable is asked for its release once, then remembered.
            if ($commands[0][0] eq '-V') {
                $done->(result(stdout => "tmux 3.8\n"));
                return sub { };
            }
            push @sent, map { $_->[0] } @commands;
            $guard //= join ' ', $commands[0]->@*
                if $commands[0][0] eq 'if-shell';
            $done->(
                result(stdout => join '', map { row($_, %value) } @commands));
            return sub { };
        },
        sub ($result) { $value = $result },
        sub ($caught) { $error = $caught }
        );
    return {
        sent      => \@sent,
        guard     => $guard,
        value     => $value,
        error     => $error,
        delivered => $delivered
    };
}
my $running = handled('terminate_program', '3.7');
T2->is([$running->{value} ? 1 : 0, $running->{delivered}],
    [1, 1], 'terminate signals the process of a running program');
my $ended = handled('terminate_program', '3.7', dead => '1', status => '0');
T2->is([$ended->{value} ? 1 : 0, $ended->{delivered}],
    [0, 0], 'terminate leaves the PID of a program that ended alone');

# From 3.8 tmux reports no process for a closed terminal, -1 for a respawn
# that failed at fork, and another ID after somebody else's respawn.
for my $pid ('', -1, 0, '12x', $$ + 1) {
    my $attempt = handled('terminate_program', '3.8', pid => $pid);
    T2->is([$attempt->{value} ? 1 : 0, map { $_->[1] } @kills],
        [1, $$],
        "terminate signals its own process when the pane reports '$pid'")
        or T2->diag($attempt->{error} // 'no error');
}
my $reused = handled('terminate_program', '3.7',
    program => handle(started => $handle->{process}{started} - 1));
T2->is(
    [$reused->{value}, scalar @kills],
    [false,            0],
    'terminate leaves a process that started at another time alone'
);

# Only tmux from 3.8a clears the terminal name of a pane it empties. Before, a
# program that is gone while tmux reports neither its process nor its end has
# left the pane.
my $gone_before =
    sub { handle(started => $handle->{process}{started} - 1) };
my $elsewhere = 'pid:[1]';
for my $case (
    ['whose pane has no terminal', 1, '3.8b', tty => ''],
    [
        'that ended unseen', 1, '3.8',
        pid     => '',
        program => $gone_before->()
    ],
    ['whose pane shows another command', 1, '3.8', own => 0, pid => ''],
    ['whose pane holds another process', 1, '3.8', pid => '791'],
    ['that closed its terminal',         0, '3.8', pid => ''],
    [
        'in another PID namespace', 0, '3.8',
        pid     => '',
        program => $gone_before->(),
        job     => $elsewhere
    ],
    ['whose terminal another one holds', 0, '3.8', program => $gone_before->()]
    )
{
    my ($which, $stale, @pane) = @$case;
    my $attempt = handled('poll_program', @pane);
    T2->is(
        [ref($attempt->{error}),                     $attempt->{value}],
        [$stale ? 'LibTmux::X::StaleReference' : '', undef],
        "poll_program of a program $which"
    );
}

# Two calls overlap on a loop, and the one that asked first hears last.
{
    my $shared = handle();
    my @later;
    my $poll = sub ($pid) {
        my %value = (
            socket_path => '/owned',
            pid         => 123,
            start_time  => 456,
            version     => '3.8',
            pane_id     => '%0',
            pane_pid    => $pid,
            pane_tty    => '/dev/pts/1',
            own         => 1
        );
        my $told;
        $server->operation('poll_program', program => $shared)->run(
            sub ($request, $done, $fail) {
                my $row = row(commands($request->{argv}), %value);
                push @later, sub { $done->(result(stdout => $row)) };
                return sub { };
            },
            sub ($result) { $told = 'runs' },
            sub ($caught) { $told = ref $caught }
        );
        return \$told;
    };
    my @told = map { $poll->($_) } $$, 791;
    $_->() for reverse @later;
    my $after = handled('close_program', '3.8', program => $shared);
    T2->is(
        [(map { $$_ } @told), ref $after->{error}, $after->{sent}],
        [('LibTmux::X::StaleReference') x 3, []],
        'a handle that found another process in its pane stays lost'
    );
}

# tmux does not answer. A removal that was not sent needs no look at the pane.
{
    my ($asked, $told) = (0);
    $server->operation('close_program', program => handle())->run(
        sub ($request, $done, $fail) {
            $asked++;
            $fail->(LibTmux::X::Timeout->new(dispatched => true));
            return sub { };
        },
        sub ($result) { },
        sub ($caught) { $told = ref $caught }
    );
    T2->is(
        [$told,                 $asked],
        ['LibTmux::X::Timeout', 1],
        'close_program waits once for a tmux that does not answer'
    );
}
for my $name (qw(capture_program close_program)) {
    T2->like(handled($name, '3.8')->{guard},
        qr/\Q#{==:own,own}\E/,
        "$name compares the command of the pane in the call that acts");
}
my $unseen =
    handled('terminate_program', '3.7', program => handle(started => undef));
T2->ok(
    scalar(ref($unseen->{error}) eq 'LibTmux::X::Transport' && !@kills),
    'terminate fails where /proc did not show the program'
) or T2->diag($unseen->{error} // 'no error');

# The ID then names another process here.
my $foreign = handled('terminate_program', '3.7', job => $elsewhere);
T2->ok(
    scalar(ref($foreign->{error}) eq 'LibTmux::X::Transport' && !@kills),
    'terminate signals nothing for a daemon in another PID namespace'
) or T2->diag($foreign->{error} // 'no error');

# Neither case hides that the pane holds another process.
T2->is(
    [
        map { ref handled('terminate_program', '3.7', own => 0, @$_)->{error} }
            [program => handle(started => undef)],
        [job => $elsewhere]
    ],
    [('LibTmux::X::StaleReference') x 2],
    'terminate reports a respawned pane before a program it cannot see'
);
$kill_fails = ESRCH;
my $gone = handled('terminate_program', '3.7');
T2->is(
    [$gone->{value}, $gone->{error}],
    [false,          undef],
    'a PID that is gone by the signal is an ended program'
);
$kill_fails = EPERM;
my $denied = handled('terminate_program', '3.7');
T2->ok(
    scalar(
        ref($denied->{error}) eq 'LibTmux::X::Transport'
            && $denied->{error}->message =~
            /\Asignal CONT to process $$ failed: /
    ),
    'a signal that cannot be delivered is an error, not an ended program'
) or T2->diag($denied->{error} // 'no error');
$kill_fails = 0;

for my $name (qw(poll capture terminate close)) {
    my $attempt = handled("${name}_program", '3.6b');
    refused($attempt, ['display-message'], "${name}_program on daemon 3.6b");
    T2->is($attempt->{delivered}, 0, 'a refused terminate signals nothing')
        if $name eq 'terminate';
}

# The ID of a reaped process can belong to another one by now.
T2->is(
    [
        map { defined LibTmux::Program::_recorded($$, $_)->{started} ? 1 : 0 }
            getppid,
        $$
    ],
    [1, 0],
    'a process is recorded only as a child of the daemon'
);
{
    my $pid = fork // die "fork: $!";
    POSIX::_exit(0) unless $pid;
    my $process;
    for (1 .. 500) {
        $process = LibTmux::Program::_process($pid);
        last if $process->{state} eq 'Z';
        select undef, undef, undef, 0.01;
    }
    T2->is(
        [
            $process->{state},
            LibTmux::Program::_running({id => $pid, %$process}) ? 1 : 0
        ],
        ['Z', 0],
        'a process that ended and is not reaped yet does not run'
    );
    waitpid $pid, 0;

    # /proc showed the placeholder or it did not, and the program is gone.
    my $started = sub ($placeholder) {
        my $row = {'@libtmux_program' => "$pid true ."};
        return LibTmux::Server::_became(handle(started => $placeholder), $row)
            ->{process}{started};
    };
    T2->is(
        [map { $started->($_) } 456, undef],
        ['',                         undef],
        'a program that ended unseen is told from one /proc never shows'
    );
}

my %dead = (pane_dead => '0', pane_dead_status => '', pane_dead_signal => '');
T2->is(LibTmux::Program::_exit({%dead}),
    undef, 'a program without a wait status has not ended');
T2->is(
    LibTmux::Program::_exit({%dead, pane_dead_status => '7'}),
    {exit_code => 7, signal => undef, signal_name => undef},
    'an exit status is reported as the exit code'
);
T2->is(
    [
        map {
            LibTmux::Program::_exit({%dead, pane_dead_signal => $_})
                ->@{qw(exit_code signal signal_name)}
        } qw(15 TERM term)
    ],
    [(undef, 15, 'TERM') x 3],
    'a signal number and a signal name in either case are the same signal'
);

# Whether a wait is over some seconds after the exit, without and with a limit.
for my $case (
    ['of a dead pane',       1, 1, 0,   true,  true],
    ['before half a second', 0, 0, 0.4, false, false],
    ['after half a second',  0, 0, 0.5, true,  true],
    ['while a pipe is open', 0, 1, 29,  false, false],
    ['after half a minute',  0, 1, 30,  true,  false]
    )
{
    my ($which, $dead, $pipe, $since, @over) = @$case;
    my $row = {pane_dead => $dead, pane_pipe => $pipe};
    T2->is([map { !!LibTmux::Program::_settled($row, $since, $_) } 0, 1],
        \@over, "a wait $which");
}
T2->is(
    [map { (LibTmux::Program::_signal($_))[0] } qw(CLD IOT POLL)],
    [map { (LibTmux::Program::_signal($_))[0] } qw(CHLD ABRT IO)],
    'two names of one signal have one number'
);

# What the caller's handler has counted before and after each step.
{
    my ($count, @counts) = (0);
    my $signal = sub { kill USR1 => $$; push @counts, $count };
    my $flags  = POSIX::SA_RESTART();
    my ($usr1) = LibTmux::Program::_signal('USR1');
    local $SIG{USR1} = 'DEFAULT';
    POSIX::sigaction($usr1,
        POSIX::SigAction->new(sub { $count++ }, undef, $flags));
    my $value = LibTmux::Server::_hold(
        sub ($let) {
            $signal->();
            $let->($signal);
            $signal->();
            return 'value';
        }
    );
    my $after = POSIX::SigAction->new;
    POSIX::sigaction($usr1, undef, $after);
    T2->is(
        [$value,  @counts, $count, $after->flags & $flags],
        ['value', 0, 2, 2, 3, $flags],
        'a handler is held, let run, and set again as it was'
    );
}

# The signal comes again while its handler runs, so Perl has it ready when that
# handler dies.
{
    my ($step, @steps) = ('let run');
    local $SIG{USR1} = sub ($name) {
        push @steps, $step;
        kill $name => $$ if @steps == 1;
        die "interrupted\n";
    };
    my $handler = $SIG{USR1};
    my @errors;
    try {
        LibTmux::Server::_hold(
            sub ($let) {
                try {
                    $let->(sub { kill USR1 => $$ })
                }
                catch ($error) { push @errors, $error }
                $step = 'pane removed';
            }
        );
    }
    catch ($error) { push @errors, $error }
    T2->is(
        [\@steps,                     \@errors, $SIG{USR1} == $handler],
        [['let run', 'pane removed'], [("interrupted\n") x 2], true],
        'a signal that comes as a handler dies waits for the removal'
    );
}

# A handler of the caller's that sets another one, as for a second Ctrl-C.
{
    my $next = sub { };
    local $SIG{USR1} = sub { $SIG{USR1} = $next };
    LibTmux::Server::_hold(
        sub ($let) {
            $let->(sub { kill USR1 => $$ });
        }
    );
    T2->ok(scalar($SIG{USR1} == $next),
        'a handler that the caller sets in the meantime stays');
}

# A signal comes just before signals are blocked, and its handler dies when they
# are.
{
    local $SIG{USR1} = sub { };
    my $set    = \&POSIX::sigprocmask;
    my $number = POSIX::SIGUSR1();
    my ($none, $mask) = map { POSIX::SigSet->new } 1, 2;
    my $caught;
    {
        no warnings 'redefine';
        local *POSIX::sigprocmask = sub ($how, $signals, @old) {
            $set->($how, $signals, @old);
            die "interrupted\n"
                if $how == POSIX::SIG_BLOCK() && $signals->ismember($number);
        };
        try {
            LibTmux::Server::_hold(sub ($let) { })
        }
        catch ($error) { $caught = $error }
    }
    $set->(POSIX::SIG_BLOCK(), $none, $mask);
    T2->is(
        [$caught,         $mask->ismember($number)],
        ["interrupted\n", 0],
        'a handler that dies as signals are blocked leaves none blocked'
    );
    $set->(
        POSIX::SIG_UNBLOCK(), POSIX::SigSet->new($number),
        POSIX::SigSet->new
    );
}

# Two signals come all the time, and both handlers die, so some come while the
# handlers are replaced and put back.
{
    my @names   = qw(USR1 USR2);
    my $signals = POSIX::SigSet->new(POSIX::SIGUSR1(), POSIX::SIGUSR2());
    my ($none, $was) = map { POSIX::SigSet->new } 1, 2;
    POSIX::sigprocmask(POSIX::SIG_BLOCK(), $signals, $was);
    my $parent = $$;
    my $sender = fork // die "fork: $!\n";
    if (!$sender) {
        my $end = time + 20;
        while (time < $end) {
            for my $name (@names) {
                CORE::kill($name, $parent) or POSIX::_exit(0);
            }
            select undef, undef, undef, 0.00001 * rand;
        }
        POSIX::_exit(0);
    }
    our $inside = false;
    my %wrong;
    my ($early, $came) = (false, 0);
    my %handler = map {
        my $name = $_;
        $name => sub {
            $came++;
            $wrong{'ran early'}++ if $early;
            die "$name\n"         if $inside;
        }
    } @names;
    my $start = sub {
        local $inside = true;
        POSIX::sigprocmask(POSIX::SIG_UNBLOCK(), $signals);
        LibTmux::Server::_hold(
            sub ($let) {
                $early = true;
                my $work = join '', map { $_ } 1 .. 20;
                $early = false;
                $let->(
                    sub {
                        $work = join '', map { $_ } 1 .. 20;
                    }
                );
            }
        );
    };
    for (1 .. 3000) {
        @SIG{@names} = @handler{@names};
        try { $start->() }
        catch ($error) { $early = false }
        my $mask = POSIX::SigSet->new;
        POSIX::sigprocmask(POSIX::SIG_BLOCK(), $signals, $mask);
        POSIX::sigpending($none);
        for my $name (@names) {
            $wrong{'not put back'}++ if $SIG{$name} != $handler{$name};
        }
        $wrong{'left blocked'}++ if $mask->ismember(POSIX::SIGUSR1());
    }
    CORE::kill('KILL', $sender);
    waitpid $sender, 0;
    @SIG{@names} = ('IGNORE') x 2;
    @SIG{@names} = ('DEFAULT') x 2;
    POSIX::sigprocmask(POSIX::SIG_SETMASK(), $was);
    T2->is(
        [\%wrong, $came > 100],
        [{},      true],
        'handlers and the signal mask are put back whenever a signal comes'
    );
}

# A capture with the rows tmux keeps above the screen, its limit, whether the
# alternate screen shows, and what differs from a pane of tmux 3.7 that stayed
# as it was.
sub screen ($bytes, $lines, $max_bytes, $size = 0, $limit = 2000,
    $on = 0, %more)
{
    my %began = (
        history_limit      => $limit,
        history_generation => '',
        pane_width         => 80,
        pane_height        => 24
    );
    my %now = (
        %began,
        history_size      => $size,
        history_added     => '',
        history_collected => '',
        alternate_on      => $on,
        %dead,
        %more
    );
    $began{history_generation} = 1 if length $now{history_generation};
    return LibTmux::Program::_screen($bytes, \%now, $lines, $max_bytes,
        \%began);
}
T2->is(
    screen("a\nb\nc\n\n\n", 2, 100),
    {output => "b\nc\n", truncated => true},
    'the last rows are kept and blank rows after them are dropped'
);
T2->is(
    [
        map { screen("a\n", 9999, 100, @$_)->{truncated} ? 1 : 0 }
            ([1800, 2000], [1801, 2000], [4, 5], [5, 5], [0, 0], [0, 2000, 1])
    ],
    [0, 1, 0, 1, 1, 1],
    'rows tmux can have dropped or covered are reported'
);
T2->is(
    [
        map {
            my ($size, %now) = @$_;
            screen("a\n", 9999, 100, $size, 2000, 0, %now)->{truncated} ? 1 : 0
        } (
            [1700, pane_height   => 124],
            [1701, pane_height   => 124],
            [588,  pane_width    => 161],
            [888,  pane_width    => 160],
            [889,  pane_width    => 81],
            [1800, pane_width    => 79],
            [1801, history_limit => 9000]
        )
    ],
    [0, 1, 1, 0, 1, 0, 1],
    'rows dropped before the pane or its limit got larger are reported'
);
T2->is(
    [
        map {
            my %count;
            @count{qw(history_added history_collected history_generation)} =
                @$_;
            screen("a\n", 9999, 100, 2000, 2000, 0, %count)->{truncated}
                ? 1
                : 0
        } ([2000, 0, 1], [2001, 1, 1], [2000, 0, 2], [0, 0, 2])
    ],
    [0, 1, 1, 0],
    'rows tmux counts as dropped and a cleared history are reported'
);
T2->is(
    [
        map { screen("a\n", 9, 9, 0, 2000, 0, @$_)->{truncated} ? 1 : 0 } (
            [pane_dead_status => '7'],
            [pane_dead_signal => '9'],
            [pane_dead_status => '7', pane_dead => '1'], []
        )
    ],
    [1, 1, 0, 0],
    'an ended program whose terminal is not read empty is reported'
);
T2->is(
    screen("a\nb\n", 2, 100, 2),
    {output => "a\nb\n", truncated => false},
    'output inside both bounds is whole'
);
T2->is(
    screen("end of a\nb\n", 2, 100, 3),
    {output => "b\n", truncated => true},
    'rows above the capture are reported, and the first row can be cut'
);
T2->is(
    screen("ab\ncd\nef\n", 9, 5),
    {output => "ef\n", truncated => true},
    'the byte bound starts at a row'
);
T2->is(
    screen("ab\ncd\nef\n", 9, 6),
    {output => "cd\nef\n", truncated => true},
    'and keeps the first row that fits whole'
);
T2->is(
    screen("x\xc3\xa9\xc3\xa9\n", 9, 4),
    {output => "\xc3\xa9\n", truncated => true},
    'a row longer than the byte bound starts at a character'
);
T2->done_testing;
