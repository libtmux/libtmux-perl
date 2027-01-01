use v5.44;
use Test2::V1;
use Scalar::Util qw(blessed);
use JSON::PP     ();
use LibTmuxFixture;

my $json = JSON::PP->new->canonical->allow_nonref;

sub failure ($code, $type, $label) {
    my $caught;
    try { $code->() } catch ($e) {
        $caught = $e
    }
    T2->ok(blessed($caught) && $caught->isa("LibTmux::X::$type"), $label)
        or T2->diag($caught // 'no exception');
}

# On a daemon older than the release the registry names, every program method
# is refused and the daemon keeps what it had.
sub refusals ($server, $version) {
    my $listing = sub {
        join '',
            map { $server->cmd(@$_)->stdout } (
            ['list-sessions', '-F', 'session #{session_id} #{session_name}'],
            ['list-panes',    '-a', '-F', 'pane #{pane_id} pid #{pane_pid}']
            );
    };
    my $before = $listing->();
    my %calls  = LibTmuxFixture->program_calls($server);
    for my $name (sort keys %calls) {
        my $caught;
        try { $server->$name($calls{$name}->@*) } catch ($e) {
            $caught = $e
        }
        my $error = blessed($caught) ? $caught->message : 'no exception';
        T2->note("$name on tmux $version: " . ref($caught) . ": $error");
        T2->ok(
            scalar(
                ref($caught) eq 'LibTmux::X::Unsupported'
                    && $error eq
                    "program-owned needs tmux 3.7 or newer; found $version"
            ),
            "$name is refused on tmux $version"
        );
    }
    T2->note("before:\n${before}after:\n" . $listing->());
    T2->is($listing->(), $before,
        'a refused program run leaves every session and pane as it was');
    T2->is([map { $_->name } $server->snapshot->sessions->@*],
        ['keep'], 'the session that existed before the calls survives');
}

# Run code while a hook answers each tmux call the library makes. The hook
# gets the call's arguments and the code that sends them. What the hook itself
# sends goes to tmux.
our $answering = false;

sub answered ($hook, $code) {
    no warnings 'redefine';
    my $send = \&LibTmux::Transport::run;
    local *LibTmux::Transport::run = sub ($class, %request) {
        my $answer = sub { $class->$send(%request) };
        return $answer->() if $answering;
        local $answering = true;
        return $hook->($request{argv}, $answer);
    };
    return $code->();
}

sub sends ($argv, $command) {
    grep { $_ eq $command } @$argv;
}

# What a call returns, or the failure it throws.
sub outcome ($code) {
    try { return $code->() }
    catch ($error) { return "$error" }
}

# The answer tmux gives when it stops a format after the first field.
sub cut ($result) {
    my $stdout = join '', map { s/\t.*\n?\z/\t\n/sr } split /^/,
        $result->stdout;
    return bless {%$result, stdout => $stdout}, ref $result;
}

sub eventually ($code, $label) {
    for (1 .. 250) {
        return if $code->();
        select undef, undef, undef, 0.02;
    }
    die "$label did not happen";
}

sub written ($file) {
    eventually(sub { -s $file }, "writing $file");
    open my $in, '<', $file or die "open $file: $!";
    chomp(my $line = readline $in);
    return $line;
}

# Every pane and what runs in it.
sub holders ($server) {
    return $server->cmd('list-panes', '-a', '-F',
        '#{pane_id} #{pane_pid} #{pane_start_command}')->stdout;
}

sub asked ($server, $program, $format) {
    return $server->cmd('display-message', '-p', '-t', $program->pane_id,
        $format)->stdout =~ s/\n\z//r;
}

# From 3.7 tmux stops expanding a format after 100 ms and answers with what it
# has.
sub cut_answers ($server, $keep) {
    my $before = holders($server);
    my @exits  = (command => ['/bin/sh', '-c', 'exit 7'], timeout => 10);
    my %place  = ('new-session' => [], 'new-window' => [session => $keep]);
    for my $create (sort keys %place) {
        my $exit = answered(
            sub ($argv, $send) {
                sends($argv, $create) ? cut($send->()) : $send->();
            },
            sub {
                outcome(
                    sub {
                        $server->run_program(@exits, $place{$create}->@*)
                            ->{exit_code};
                    }
                );
            }
        );
        T2->is(
            [$exit, holders($server)],
            [7,     $before],
            "a run whose $create receipt was cut off finds its pane"
        );
    }

    # The command that starts the program is sent once, so its answer is left
    # whole here.
    my %asked;
    my $exit = answered(
        sub ($argv, $send) {
            my $result = $send->();
            return $asked{"@$argv"}++ % 2 || sends($argv, 'respawn-pane')
                ? $result
                : cut($result);
        },
        sub {
            outcome(sub { $server->run_program(@exits)->{exit_code} });
        }
    );
    T2->is(
        [$exit, holders($server)],
        [7,     $before],
        'a run asks again for each record that was cut off'
    );

    my $start =
        sub { $server->start_program(command => ['/bin/sleep', '120']) };
    failure(
        sub {
            answered(
                sub ($argv, $send) {
                    sends($argv, 'respawn-pane') ? cut($send->()) : $send->();
                },
                $start
            );
        },
        'Codec',
        'a start fails when tmux names no process for the program'
    );
    T2->is(holders($server), $before, 'and removes the pane it created');
    failure(
        sub {
            answered(
                sub ($argv, $send) {
                    my $result = $send->();
                    LibTmux::X::Timeout->throw(
                        message    => 'no answer in time',
                        dispatched => true
                    ) if sends($argv, 'new-session');
                    return $result;
                },
                $start
            );
        },
        'Timeout',
        'a start reports that tmux did not answer in time'
    );
    T2->is(holders($server), $before, 'and removes the pane tmux had created');
}

# The user's hooks run in the calls that set them off. One can print into the
# answer, fail the call or make tmux wait, after its commands have run.
sub user_hooks ($server, $keep) {
    my $before = holders($server);
    my @exits  = (command => ['/bin/sh', '-c', 'exit 7'], timeout => 10);
    my %body   = (
        fails  => 'run-shell "exit 1"',
        prints => 'run-shell "echo hook"',
        waits  => 'run-shell "sleep 0.1"',
        errs   => 'kill-pane -t %999'
    );
    for my $does (sort keys %body) {
        my %exit;
        my %hook = (
            'after-new-window'  => [session => $keep],
            'after-new-session' => [],
            'after-set-option'  => [],

            # Runs between the program and the answers that follow it.
            'after-set-hook'        => [],
            'after-kill-pane'       => [],
            'after-display-message' => [],

            # What this hook prints is in the output of the program.
            'after-capture-pane' => []
        );
        for my $hook (sort keys %hook) {
            outcome(
                sub { $server->cmd('set-hook', '-g', $hook, $body{$does}) });
            $exit{$hook} = outcome(
                sub {
                    $server->run_program(@exits, $hook{$hook}->@*)->{exit_code};
                }
            );
            outcome(sub { $server->cmd('set-hook', '-gu', $hook) });
        }
        T2->is(
            [\%exit,                       holders($server)],
            [{map { $_ => 7 } keys %hook}, $before],
            "a run goes on after a hook that $does and removes its pane"
        );
    }

    # The active pane of the session is the hook's, not the program's.
    $server->cmd(
        'set-hook',          '-g',
        'after-new-session', 'split-window -h "exec sleep 119"'
    );
    my $program = $server->start_program(command => ['/bin/sleep', '120']);
    $server->cmd('set-hook', '-gu', 'after-new-session');
    T2->is(
        asked($server, $program, '#{pane_start_command}'),
        '/bin/sleep 120',
        'a hook that splits the window keeps its own pane'
    );
    $server->close_program(program => $program);
    my @left = grep { index($before, $_) < 0 } split /^/, holders($server);
    T2->like(
        \@left,
        [qr/\A%[0-9]+ [0-9]+ "exec sleep 119"\n\z/],
        'and closing the program leaves that pane'
    );
    $server->cmd('kill-pane', '-t', (split ' ', $left[0])[0]);
}

# An older daemon answers from the call that creates the pane on.
sub older_daemon ($server, $version) {
    my $before = holders($server);
    my $created;
    failure(
        sub {
            answered(
                sub ($argv, $send) {
                    my $result = $send->();
                    $created ||= sends($argv, 'new-session');
                    return $result unless $created;
                    my $stdout = $result->stdout;
                    $stdout =~ s/\t\Q$version\E(?=\t)/\t3.6b/;
                    return bless {%$result, stdout => $stdout}, ref $result;
                },
                sub {
                    $server->start_program(command => ['/bin/sleep', '120']);
                }
            );
        },
        'Unsupported',
        'a start reads the release again before it runs the program'
    );
    T2->is(holders($server), $before,
        'and removes the pane it created on an older daemon');
}

# tmux drops the oldest rows of a full history and tells nobody.
sub dropped_rows ($server) {
    my @drawn = LibTmuxFixture->drawn;
    $server->cmd('set-option', '-g', 'history-limit', '50');
    my $printed = sub ($rows) {
        my $run = $server->run_program(
            command => ['/bin/sh', '-c', 'seq 1 "$0"; "$@"', $rows, @drawn],
            lines   => 1000,
            timeout => 10
        );
        return [scalar(() = $run->{output} =~ /\n/g), $run->{truncated}];
    };
    my $lost = $printed->(200);
    T2->ok(scalar($lost->[0] < 200 && $lost->[1]),
        'a run whose first rows tmux dropped says rows were left out')
        or T2->diag($json->encode($lost));
    T2->is(
        $printed->(60),
        [60, false],
        'and one whose rows are all there says so'
    );
    $server->cmd('set-option', '-gu', 'history-limit');
}

# Another daemon takes the socket just before a command is sent. Its panes
# have the same IDs.
sub other_daemon ($server, $root, $command, $code) {
    my $others;
    answered(
        sub ($argv, $send) {
            return $send->() if $others || !sends($argv, $command);
            $server->kill_server;
            delete $server->{fixture_pid};
            eventually(
                sub {
                    try { $server->cmd('list-sessions'); return false }
                    catch ($error) { return true }
                },
                'the end of the first daemon'
            );
            $server->new_session(
                name    => 'other',
                command => ['/bin/sleep', '120']
            );
            $server->cmd('split-window', '-d', '-t', 'other:', '/bin/sleep',
                '120');
            $others = holders($server);
            return $send->();
        },
        $code
    );
    return $others;
}

sub other_daemons () {
    my %call = (
        'a start' => [
            'respawn-pane',
            sub ($server, $program) {
                $server->start_program(command => ['/bin/sleep', '60']);
            }
        ],
        'a cancelled start' => [
            'respawn-pane',
            sub ($server, $program) {
                my $asked = 0;
                $server->_run(
                    $server->_operation(
                        'start_program',
                        {command => ['/bin/sleep', '60']},
                        -gone => sub { ++$asked > 2 }
                    )
                );
            }
        ],
        'close_program' => [
            'kill-pane',
            sub ($server, $program) {
                $server->close_program(program => $program);
            }
        ],
        'capture_program' => [
            'capture-pane',
            sub ($server, $program) {
                $server->capture_program(program => $program);
            }
        ]
    );
    for my $name (sort keys %call) {
        my ($command, $code) = $call{$name}->@*;
        LibTmuxFixture->run(
            sub ($server, $root) {
                $server->new_session(
                    name    => 'keep',
                    command => ['/bin/sleep', '120']
                );
                my $program =
                    $server->start_program(command => ['/bin/sleep', '120'])
                    if $command ne 'respawn-pane';
                my $others = other_daemon(
                    $server, $root, $command,
                    sub {
                        if ($command eq 'kill-pane') {
                            $code->($server, $program);
                            return;
                        }
                        failure(sub { $code->($server, $program) },
                            'StaleReference',
                            "$name reports that another daemon answers");
                    }
                );
                T2->is(holders($server), $others,
                    "$name leaves the panes of another daemon as they were");
            }
        );
    }
}

# A program that ignores HUP and has closed its terminal. From 3.8 tmux
# reports no process ID for its pane.
sub deaf_program ($server, $file, $version) {
    my $program = $server->start_program(
        command => [
            '/bin/sh',
            '-c',
            'trap "" HUP; echo $$ >"$1";'
                . ' exec sleep 120 >/dev/null 2>&1 </dev/null',
            'sh',
            $file
        ]
    );
    my $pid = written($file);
    eventually(sub { asked($server, $program, '#{pane_pid}') eq '' },
        'the loss of the process ID')
        if $server->at_least($version, '3.8');
    return ($program, $pid);
}

sub recorded_process ($server, $root, $version) {
    my $before = holders($server);
    my ($program, $pid) = deaf_program($server, "$root/quiet-pid", $version);
    my @kill = (program => $program, signal => 'KILL');
    T2->is(outcome(sub { $server->terminate_program(@kill) }),
        true, 'terminate signals a program that closed its terminal');
    my $signal = outcome(
        sub {
            $server->wait_program(program => $program, timeout => 10)
                ->{signal_name};
        }
    );
    T2->is(
        [$signal, scalar kill(0, $pid)],
        ['KILL',  0],
        'KILL and a wait end a program that ignores HUP'
    );
    $server->close_program(program => $program);
    T2->is(holders($server), $before, 'and its pane is removed');
}

# Somebody else runs respawn-pane on the program's pane.
sub respawned ($server, $root, $version) {
    my $other = sub ($program, @argv) {
        $server->cmd('respawn-pane', '-k', '-t', $program->pane_id, '--',
            @argv);
    };
    my $refused = sub ($program, $state) {
        for my $name (qw(poll wait capture close)) {
            my $method = "${name}_program";
            failure(
                sub {
                    $server->$method(
                        program => $program,
                        $name eq 'wait' ? (timeout => 1) : ()
                    );
                },
                'StaleReference',
                "$method refuses a replacement that $state"
            );
        }
        T2->like(
            holders($server),
            qr/^\Q@{[$program->pane_id]}\E /m,
            'and the pane of the replacement stays'
        );
        outcome(sub { $server->cmd('kill-pane', '-t', $program->pane_id) });
    };
    my $before = holders($server);
    my $exits  = [command => ['/bin/sh', '-c', 'exit 7']];

    my $ended = $server->start_program(@$exits);
    $server->wait_program(program => $ended, timeout => 10);
    $server->cmd('break-pane', '-d', '-s', $ended->pane_id);
    T2->is($server->poll_program(program => $ended)->{exit_code},
        7, 'moving the pane keeps the exit of the program');
    $other->($ended, '/bin/sh', '-c', 'exit 42');
    eventually(sub { asked($server, $ended, '#{pane_dead_status}') eq '42' },
        'the exit of the replacement');
    T2->is(outcome(sub { $server->terminate_program(program => $ended) }),
        false, 'terminate signals nothing after the program ended');
    $refused->($ended, 'exited');

    if ($server->at_least($version, '3.8')) {
        my $emptied = $server->start_program(@$exits);
        $server->wait_program(program => $emptied, timeout => 10);
        $server->cmd('respawn-pane', '-k', '-E', '-t', $emptied->pane_id);
        $refused->($emptied, 'is an empty pane');
    }

    my ($program, $pid) = deaf_program($server, "$root/replaced", $version);
    $other->($program, '/bin/sleep', '120');
    my $replacement = asked($server, $program, '#{pane_pid}');
    my @kill        = (program => $program, signal => 'KILL');
    T2->is(outcome(sub { $server->terminate_program(@kill) }),
        true, 'terminate signals the program after its pane was respawned');
    select undef, undef, undef, 0.3;
    T2->is([map { scalar kill 0, $_ } $pid, $replacement],
        [0, 1], 'and not the replacement');
    $refused->($program, 'runs');

    # The pane is respawned between the check and the command.
    for my $case (['capture_program', 'capture-pane'],
        ['close_program', 'kill-pane'])
    {
        my ($method, $command) = @$case;
        my $late = $server->start_program(@$exits);
        $server->wait_program(program => $late, timeout => 10);
        my $done;
        failure(
            sub {
                answered(
                    sub ($argv, $send) {
                        $other->($late, '/bin/sleep', '120')
                            if sends($argv, $command) && !$done++;
                        return $send->();
                    },
                    sub { $server->$method(program => $late) }
                );
            },
            'StaleReference',
            "$method refuses a pane respawned just before $command"
        );
        outcome(sub { $server->cmd('kill-pane', '-t', $late->pane_id) });
    }
    T2->is(holders($server), $before, 'every pane of these runs is gone');
}

# The caller goes away while tmux is told to run the program.
sub cancelled_late ($server) {
    my $before = holders($server);
    my ($gone, $ran);
    failure(
        sub {
            answered(
                sub ($argv, $send) {
                    my $result = $send->();
                    $gone = $ran = $result->success
                        if sends($argv, 'respawn-pane');
                    return $result;
                },
                sub {
                    $server->_run(
                        $server->_operation(
                            'start_program',
                            {command => ['/bin/sleep', '120']},
                            -gone => sub { $gone }
                        )
                    );
                }
            );
        },
        'Cancelled',
        'a start cancelled once the program runs reports it'
    );
    T2->ok($ran, 'tmux had run the program');
    T2->is(holders($server), $before, 'and the pane is removed');

    # Somebody else respawns the pane before the start sees the cancel.
    $gone = false;
    my @other;
    outcome(
        sub {
            answered(
                sub ($argv, $send) {
                    my $result = $send->();
                    return $result unless sends($argv, 'respawn-pane');
                    ($other[0]) =
                        holders($server) =~ /^(%[0-9]+) .*sleep 119$/m;
                    $server->cmd('respawn-pane', '-k', '-t', $other[0],
                        'exec sleep 118');
                    $gone = true;
                    return $result;
                },
                sub {
                    $server->_run(
                        $server->_operation(
                            'start_program',
                            {command => ['/bin/sleep', '119']},
                            -gone => sub { $gone }
                        )
                    );
                }
            );
        }
    );
    T2->like(
        holders($server),
        qr/^\Q$other[0]\E [0-9]+ .*sleep 118/m,
        'a cancelled start leaves a pane somebody else respawned'
    );
    outcome(sub { $server->cmd('kill-pane', '-t', $other[0]) });
}
LibTmuxFixture->run(
    sub ($server, $root) {
        my $keep = $server->new_session(
            name    => 'keep',
            command => ['/bin/sleep', '120']
        );
        my $version =
            $server->cmd('display-message', '-p', '#{version}')->stdout =~
            s/\n\z//r;
        return refusals($server, $version)
            unless $server->at_least($version, '3.7');
        my $panes = sub {
            [sort map { $_->id } $server->snapshot->panes->@*]
        };
        my $before = $panes->();

        # tmux can drop the last output of a program that exits at once, so
        # each program whose output is asserted waits until tmux has drawn it.
        my @drawn = LibTmuxFixture->drawn;
        my $drawn = LibTmuxFixture->drawn_code;

        my $seven = $server->run_program(
            command => [
                '/bin/sh', '-c', 'echo last words; "$@"; exit 7', 'sh', @drawn
            ],
            timeout => 10
        );
        T2->note('exit 7: ' . $json->encode($seven));
        T2->is(
            $seven,
            {
                exit_code   => 7,
                signal      => undef,
                signal_name => undef,
                output      => "last words\n",
                truncated   => false
            },
            'exit code 7 and the final output are reported'
        );
        my $killed = $server->run_program(
            command => ['/bin/sh', '-c', 'kill -TERM $$'],
            timeout => 10
        );
        T2->note('signalled: ' . $json->encode($killed));
        T2->is(
            [$killed->@{qw(exit_code signal signal_name)}],
            [undef, 15, 'TERM'],
            'a program ended by a signal reports the signal'
        );

        # tmux reports the pane dead before this library reads anything.
        my $fast =
            $server->start_program(command => ['/bin/sh', '-c', 'exit 3']);
        my $dead = '';
        for (1 .. 200) {
            $dead = $server->cmd('display-message', '-p', '-t', $fast->pane_id,
                '#{pane_dead}#{pane_dead_status}')->stdout;
            last if $dead eq "13\n";
            select undef, undef, undef, 0.02;
        }
        T2->is($dead, "13\n", 'tmux kept the pane of a program that exited');
        my $first = $server->poll_program(program => $fast);
        T2->note('first read after exit: ' . $json->encode($first));
        T2->is($first->{exit_code}, 3,
            'a program that exited before the first read is still observed');
        $server->close_program(program => $fast);
        T2->is($server->close_program(program => $fast),
            undef, 'closing a removed program again is safe');
        failure(sub { $server->poll_program(program => $fast) },
            'NoSuchTarget', 'a closed program no longer answers');

        T2->note( 'panes before: '
                . $json->encode($before)
                . ' after: '
                . $json->encode($panes->()));
        T2->is($panes->(), $before,
            'cleanup removes each program pane and no earlier pane');
        T2->is([map { $_->name } $server->snapshot->sessions->@*],
            ['keep'], 'the session that existed before the calls survives');

        my @literal = ('a b', '$HOME', '', 'semi;', '#{pane_id}', '*', '\\;');
        my $echo    = $server->run_program(
            command => [
                $^X,  '-e', 'print map { "[$_]\n" } @ARGV; ' . $drawn,
                '--', @literal
            ],
            timeout => 10
        );
        T2->note('argv seen by the program: ' . $json->encode($echo->{output}));
        T2->is(
            $echo->{output},
            join('', map { "[$_]\n" } @literal),
            'space, $, empty, trailing ; and format arguments arrive unchanged'
        );
        my $single = "$root/one arg;";
        open my $script, '>', $single or die "Write $single: $!";
        print {$script} "#!/bin/sh\necho \"alone \$#\"\n'$^X' -e '$drawn'\n";
        close $script;
        chmod 0700, $single or die "chmod $single: $!";
        my $alone = $server->run_program(command => [$single], timeout => 10);
        T2->note('one-element argv: ' . $json->encode($alone));
        T2->is(
            [$alone->@{qw(exit_code output)}],
            [0, "alone 0\n"],
            'a one-element argv runs that executable and no shell splits it'
        );

        my $placed = $server->run_program(
            command => [
                '/bin/sh', '-c',
                'pwd; echo "$LIBTMUX_PROGRAM"; stty size; "$@"',
                'sh', @drawn
            ],
            cwd         => $root,
            environment => {LIBTMUX_PROGRAM => 'a b;$x'},
            width       => 100,
            height      => 30,
            timeout     => 10
        );
        T2->is(
            $placed->{output},
            "$root\na b;\$x\n30 100\n",
            'cwd, environment and geometry reach the program'
        );

        # tmux and env start a program, so a locale that is not installed and
        # a module Perl cannot load reach the program and change nothing.
        my %hostile = (LC_ALL => 'xx_XX.UTF-8', PERL5OPT => '-MNoSuchModule');
        my $quiet   = "$root/quiet";
        open $script, '>', $quiet or die "Write $quiet: $!";
        print {$script} "#!/bin/sh\necho \"\$LC_ALL \$PERL5OPT\"\n"
            . "unset LC_ALL PERL5OPT\n'$^X' -e '$drawn'\n";
        close $script;
        chmod 0700, $quiet or die "chmod $quiet: $!";
        my $hears = sub ($label, %start) {
            for my $argv ([$quiet], [$quiet, 'x']) {
                my $run = $server->run_program(
                    command => $argv,
                    timeout => 10,
                    %start
                );
                T2->is(
                    [$run->@{qw(exit_code output)}],
                    [0, "xx_XX.UTF-8 -MNoSuchModule\n"],
                    "$label reaches a program of "
                        . @$argv
                        . ' arguments, and only the program writes'
                );
            }
        };
        $hears->('environment', environment => \%hostile);
        $server->cmd('set-environment', '-g', $_, $hostile{$_})
            for sort keys %hostile;
        $hears->("the daemon's environment");
        $server->cmd('set-environment', '-gu', $_) for sort keys %hostile;

        # The loader prints one line for each process it starts here, and in
        # one row the placeholder's line scrolls into the history.
        $server->cmd('set-environment', '-g', 'LD_PRELOAD', '/missing.so');
        my $loader = $server->run_program(
            command =>
                ['/bin/sh', '-c', 'unset LD_PRELOAD; "$@"', 'sh', @drawn],
            width   => 200,
            height  => 1,
            timeout => 10
        );
        $server->cmd('set-environment', '-gu', 'LD_PRELOAD');
        T2->is(scalar(() = $loader->{output} =~ /missing\.so/g),
            1, "the placeholder's output is not the program's");

        # tmux writes its own value over -e for these names.
        my %named = (
            PATH      => '/nowhere:/usr/bin:/bin',
            PWD       => '/nowhere',
            SHELL     => '/bin/none',
            TMUX_PANE => '%none'
        );
        my $told = $server->run_program(
            command => [
                '/bin/sh',
                '-c',
                'tr "\0" "\n" </proc/$$/environ'
                    . ' | grep -E "^(PATH|PWD|SHELL|TMUX_PANE)=" | sort; "$@"',
                'sh',
                @drawn
            ],
            environment => \%named,
            timeout     => 10
        );
        T2->is(
            $told->{output},
            join('', map { "$_=$named{$_}\n" } sort keys %named),
            'environment sets the names tmux sets itself'
        );

        # tmux says nothing when it cannot execute a program; env does. tmux
        # can drop the last output of a program that exits at once, so env's
        # reason is read from the first run that kept it.
        my $silent =
            $server->run_program(command => ['/nonexistent/program', 'x']);
        T2->is([$silent->@{qw(exit_code output)}],
            [1, ''], 'a missing program of 2 arguments exits with 1');
        my $missing;
        for (1 .. 5) {
            $missing =
                $server->run_program(command => ['/nonexistent/program']);
            last if length $missing->{output};
        }
        T2->is($missing->{exit_code},
            127, 'a missing program of 1 argument exits with 127');
        T2->like($missing->{output}, qr{/nonexistent/program},
            'and env names it');

        my $long = $server->start_program(
            command => [$^X, '-e', 'print "row $_\n" for 1 .. 300; ' . $drawn],
            session => $keep
        );
        T2->is(
            [
                $long->session_id,
                $server->wait_program(program => $long, timeout => 10)
                    ->{exit_code}
            ],
            [$keep->id, 0],
            'a program in a window of an existing session is awaited'
        );
        T2->is(
            $server->capture_program(program => $long, lines => 3),
            {output => "row 298\nrow 299\nrow 300\n", truncated => true},
            'capture keeps the last rows and says rows were left out'
        );
        my $every =
            $server->capture_program(program => $long, lines => 3_000_000_000);
        T2->is(
            [
                scalar(() = $every->{output} =~ /^row [0-9]+$/mg),
                $every->{truncated}
            ],
            [300, false],
            'a row count above what tmux can read still returns every row'
        );
        T2->is(
            $server->capture_program(program => $long, max_bytes => 12),
            {output => "row 300\n", truncated => true},
            'capture keeps whole rows inside the byte bound'
        );
        $server->close_program(program => $long);

        my $sleeper = $server->start_program(
            command => ['/bin/sleep', '120'],
            session => $keep
        );
        T2->is($server->poll_program(program => $sleeper),
            undef, 'a running program has no exit yet');
        failure(
            sub { $server->wait_program(program => $sleeper, timeout => 0.2) },
            'Timeout',
            'a wait past its timeout throws and leaves the program'
        );
        T2->ok(
            $server->terminate_program(program => $sleeper),
            'terminate signals the running program'
        );
        my $ended = $server->wait_program(program => $sleeper, timeout => 10);
        T2->note('terminated: ' . $json->encode($ended));
        T2->is($ended->{signal_name}, 'TERM',
            'the wait after terminate reports the signal');
        T2->ok(
            !$server->terminate_program(program => $sleeper),
            'terminate does not signal a program that ended'
        );
        $server->close_program(program => $sleeper);
        T2->is($panes->(), $before,
            'a program window in an existing session is removed alone');

        # tmux closes the terminal and signals nothing, so a program that
        # ignores HUP outlives its pane until it is killed.
        my $deaf = $server->start_program(
            command => [
                '/bin/sh', '-c', 'trap "" HUP; echo $$ >"$1"; exec sleep 120',
                'sh',      "$root/deaf"
            ]
        );
        for (1 .. 200) {
            last if -s "$root/deaf";
            select undef, undef, undef, 0.02;
        }
        open my $deaf_pid, '<', "$root/deaf" or die "open $root/deaf: $!";
        chomp(my $pid = readline $deaf_pid);
        $server->close_program(program => $deaf);
        select undef, undef, undef, 0.3;
        T2->ok(scalar(kill 0, $pid),
            'removing the pane leaves a program that ignores HUP running');
        kill 'KILL', $pid;

        cut_answers($server, $keep);
        recorded_process($server, $root, $version);
        respawned($server, $root, $version);
        cancelled_late($server);
        user_hooks($server, $keep);
        dropped_rows($server);
        older_daemon($server, $version);
        other_daemons();
    }
);
T2->done_testing;
