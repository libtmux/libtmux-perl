use v5.44;
use Test2::V1;
use Scalar::Util qw(blessed);
use LibTmuxFixture;

sub failure ($code, $type, $label) {
    my $caught;
    try { $code->() } catch ($e) {
        $caught = $e
    }
    T2->ok(blessed($caught) && $caught->isa("LibTmux::X::$type"), $label)
        or T2->diag($caught // 'no exception');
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

    # A hook of the user's prints the library's row once more, for a pane of the
    # user's. tmux names the format of the command in a variable.
    for my $create (sort keys %place) {
        $server->cmd('set-hook', '-g', "after-$create",
            q(display-message -p -t keep: '#{E:hook_flag_F}'));
        my @copied;
        my $exit = answered(
            sub ($argv, $send) {
                my $result = $send->();
                return $result unless sends($argv, $create);
                (undef, @copied) = split /^/, $result->stdout;
                return bless {
                    %$result,
                    stdout => join '',
                    "\t\n", @copied
                    },
                    ref $result;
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
        $server->cmd('set-hook', '-gu', "after-$create");
        T2->is(
            [$exit, scalar @copied, holders($server)],
            [7,     1,              $before],
            "and takes no other pane that follows a cut $create receipt"
        );
    }

    for my $hook (false, true) {
        $server->cmd('set-hook', '-g',
            'after-display-message', 'run-shell "exit 1"')
            if $hook;
        my %asked;
        my $exit = answered(
            sub ($argv, $send) {
                my $result = $send->();
                my $same   = "@$argv" =~ s/libtmux-[-0-9]+/mark/gr;
                return $asked{$same}++ % 2 ? $result : cut($result);
            },
            sub {
                outcome(sub { $server->run_program(@exits)->{exit_code} });
            }
        );
        $server->cmd('set-hook', '-gu', 'after-display-message') if $hook;
        T2->is(
            [$exit, holders($server)],
            [7,     $before],
            'a run asks again for each record that was cut off'
                . ($hook ? ' when a hook fails the call too' : '')
        );
    }

    # tmux cuts off what it records about the program it has started.
    my $record = '#{pane_pid} #{pane_start_command} .';
    my $cut    = 0;
    {
        no warnings 'redefine';
        my $send = \&LibTmux::Transport::run;
        local *LibTmux::Transport::run = sub ($class, %request) {
            my @argv = $request{argv}->@*;
            $cut += s/\A\Q$record\E\z/#{pane_pid} / for @argv;
            return $class->$send(%request, argv => \@argv);
        };
        my $exit =
            outcome(sub { $server->run_program(@exits)->{exit_code} });
        T2->is(
            [$cut, $exit, holders($server)],
            [1,    7,     $before],
            'a record of the program that was cut off is made again'
        );
    }

    # tmux did what the call says and its answer did not arrive in time.
    for my $last ('new-session', 'respawn-pane') {
        failure(
            sub {
                answered(
                    sub ($argv, $send) {
                        my $result = $send->();
                        LibTmux::X::Timeout->throw(
                            message    => 'no answer in time',
                            dispatched => true
                        ) if sends($argv, $last);
                        return $result;
                    },
                    sub {
                        $server->start_program(
                            command => ['/bin/sleep', '120']);
                    }
                );
            },
            'Timeout',
            "a start reports that the answer to $last did not arrive"
        );
        T2->is(holders($server), $before,
            'and removes the pane tmux had created');
    }
}

# The user's hooks run in the calls that set them off. One can print into the
# answer, fail the call or make tmux wait, after its commands have run.
sub user_hooks ($server, $keep) {
    my $before = holders($server);
    my @exits  = (command => ['/bin/sh', '-c', 'exit 7'], timeout => 10);
    my @new    = ('after-new-session', 'after-new-window');
    my %case   = (
        fails => [
            'run-shell "exit 1"',
            @new,
            map { "after-$_" }
                qw(set-option display-message kill-pane capture-pane)
        ],
        prints => ['run-shell "echo hook"', @new, 'after-display-message'],

        # Comes between the program and the answers that follow it.
        waits => [
            'run-shell "sleep 0.05"', 'after-set-option',
            'after-display-message'
        ]
    );
    for my $does (sort keys %case) {
        my ($body, @hooks) = $case{$does}->@*;
        my %exit;
        for my $hook (@hooks) {
            outcome(sub { $server->cmd('set-hook', '-g', $hook, $body) });
            my @place = $hook eq 'after-new-window' ? (session => $keep) : ();
            $exit{$hook} = outcome(
                sub { $server->run_program(@exits, @place)->{exit_code} });
            outcome(sub { $server->cmd('set-hook', '-gu', $hook) });
        }
        T2->is(
            [\%exit,                   holders($server)],
            [{map { $_ => 7 } @hooks}, $before],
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

# tmux creates no pane, and a hook of the user's prints the row the library asked
# for, of a pane of the user's or of another running program, with either exit
# code 1 or 0 (via ; run-shell 'true').
sub refused_create ($server) {
    my $other  = $server->start_program(command => ['/bin/sleep', '120']);
    my $before = holders($server);
    for my $target ('keep:', $other->pane_id) {
        for my $tail ('', q( ; run-shell 'true')) {
            my $label = $target eq 'keep:' ? "user pane" : "another program";
            my $exit  = $tail              ? 'exit 0'    : 'exit 1';
            $server->cmd('set-hook', '-g', 'command-error',
                "display-message -p -t $target '#{E:hook_flag_F}'$tail");
            my $told = outcome(
                sub {
                    $server->start_program(
                        command => ['/bin/sleep', '120'],
                        width   => 100_000
                    );
                }
            );
            $server->cmd('set-hook', '-gu', 'command-error');
            my $want =
                $tail
                ? qr/\ALibTmux::X::Codec: tmux did not say which pane it created/
                : qr/\ALibTmux::X::Command: width too large\z/;
            T2->like($told, $want,
                "refused start ($label, $exit) fails without adopting a pane");
            T2->ok(index($told, $other->pane_id) < 0,
                "refused start ($label, $exit) error omits foreign pane ID");
            T2->is(holders($server), $before,
                "refused start ($label, $exit) leaves every pane untouched");
            T2->is(
                $server->poll_program(program => $other),
                undef,
                "refused start ($label, $exit) leaves the other program running"
            );
        }
    }
    my $plain = outcome(
        sub {
            $server->start_program(
                command => ['/bin/sleep', '120'],
                width   => 100_000
            );
        }
    );
    T2->is(
        [$plain,                                 holders($server)],
        ['LibTmux::X::Command: width too large', $before],
        'a start that tmux refuses says why'
    );
    $server->close_program(program => $other);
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
        'a start in a session' => [
            'new-window',
            sub ($server, $program) {
                $server->start_program(
                    command => ['/bin/sleep', '60'],
                    session => $program
                );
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
        'terminate_program' => [
            'if-shell',
            sub ($server, $program) {
                $server->terminate_program(program => $program);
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
                    command => ['/bin/sleep', '600']
                );
                my $program =
                      $command eq 'respawn-pane' ? undef
                    : $command eq 'new-window'
                    ? $server->snapshot->sessions->first
                    : $server->start_program(command => ['/bin/sleep', '120']);
                my $others = other_daemon(
                    $server, $root, $command,
                    sub {
                        if ($command eq 'kill-pane') {
                            T2->is(outcome(sub { $code->($server, $program) }),
                                undef, "$name takes the pane for gone");
                            return;
                        }
                        failure(sub { $code->($server, $program) },
                            'StaleReference',
                            "$name reports that another daemon answers");
                    }
                );
                T2->is(holders($server), $others,
                    "$name leaves the panes of another daemon as they were");
            },
            timeout => 5
        );
    }
}

# Somebody else kills the pane of a program.
sub gone_pane ($server) {
    my @exits = (command => ['/bin/sh', '-c', 'exit 7']);
    my $kill  = sub { $server->cmd('kill-pane', '-t', $_[0]) };

    my $program = $server->start_program(@exits);
    $kill->($program->pane_id);
    for my $name (qw(poll wait capture terminate)) {
        my $method = "${name}_program";
        failure(sub { $server->$method(program => $program) },
            'NoSuchTarget', "$method reports that the pane is gone");
    }
    T2->is(outcome(sub { $server->close_program(program => $program) }),
        undef, 'and close_program has nothing to do');

    my $capture = $server->can('capture_program');
    no warnings 'redefine';
    local *LibTmux::Server::capture_program = sub ($self, %args) {
        $kill->($args{program}->pane_id);
        return $self->$capture(%args);
    };
    failure(sub { $server->run_program(@exits) },
        'NoSuchTarget', 'and so does a run whose program has ended');

    failure(
        sub {
            answered(
                sub ($argv, $send) {
                    my $result = $send->();
                    $kill->($result->stdout =~ /\t(%[0-9]+)\t/)
                        if sends($argv, 'new-session');
                    return $result;
                },
                sub { $server->start_program(@exits) }
            );
        },
        'NoSuchTarget',
        'and a start before the program runs'
    );
}

# tmux does not answer the command that removes the pane of a run.
sub failed_removal ($server) {
    my $before = holders($server);
    my @run    = (command => ['/bin/sh', '-c', 'exit 7']);
    my $ran    = answered(
        sub ($argv, $send) {
            LibTmux::X::Timeout->throw(
                message    => 'no answer in time',
                dispatched => true
            ) if sends($argv, 'kill-pane');
            return $send->();
        },
        sub {
            outcome(
                sub {
                    my $ended = $server->run_program(@run);
                    [$ended->{exit_code}, ref $ended->{cleanup_error}];
                }
            );
        }
    );
    my ($left) = grep { index($before, $_) < 0 } split /^/, holders($server);
    T2->is(
        [$ran,                       ($left // '') =~ /exit 7/],
        [[7, 'LibTmux::X::Timeout'], 1],
        'a run whose pane stays returns its exit and says why'
    );
    outcome(sub { $server->cmd('kill-pane', '-t', (split ' ', $left)[0]) });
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

    # The daemon answers as one in another container would.
    my $local = $server->start_program(command => ['/bin/sleep', '120']);
    failure(
        sub {
            answered(
                sub ($argv, $send) {
                    my $result = $send->();
                    return $result
                        unless grep { /readlink/ } @$argv;
                    return bless {%$result, stdout => ''}, ref $result;
                },
                sub { $server->terminate_program(program => $local) }
            );
        },
        'Transport',
        'terminate refuses a daemon in another PID namespace'
    );
    T2->is($server->poll_program(program => $local),
        undef, 'and signals nothing');
    $server->close_program(program => $local);
}

# Somebody else runs respawn-pane on the program's pane.
sub respawned ($server, $root, $version) {
    my $other = sub ($program, @argv) {
        $server->cmd('respawn-pane', '-k', '-t', $program->pane_id, '--',
            @argv);
    };
    my $refused = sub ($program, $state, @more) {
        for my $name (qw(poll wait capture close), @more) {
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
    };
    my $remove = sub ($program) {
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
    failure(sub { $server->terminate_program(program => $ended) },
        'StaleReference', 'terminate has nothing left to signal');
    $refused->($ended, 'exited');
    $remove->($ended);

    if ($server->at_least($version, '3.8')) {
        my $emptied = $server->start_program(@$exits);
        $server->wait_program(program => $emptied, timeout => 10);
        $server->cmd('respawn-pane', '-k', '-E', '-t', $emptied->pane_id);
        $refused->($emptied, 'is an empty pane');
        $remove->($emptied);

        my $hooked = sub ($program, $dies) {
            $server->cmd('set-option', '-g', '@emptied', '0');
            $server->cmd('set-hook', '-g', 'pane-died',
                      'respawn-pane -k -E -t '
                    . $program->pane_id
                    . ' ; set-option -g @emptied 1');
            $dies->();
            eventually(sub { asked($server, $program, '#{@emptied}') eq '1' },
                'the pane-died hook');
            $server->cmd('set-hook', '-gu', 'pane-died');
        };
        my $stopped = $server->start_program(command => ['/bin/sleep', '120']);
        $hooked->(
            $stopped, sub { $server->terminate_program(program => $stopped) }
        );
        $refused->($stopped, 'is a pane a hook emptied');
        $remove->($stopped);

        # tmux 3.8 itself shows no sign of this one.
        if ($server->at_least($version, '3.8a')) {
            my ($deaf, $pid) = deaf_program($server, "$root/emptied", $version);
            $hooked->($deaf, sub { $server->run_program(@$exits) });
            $refused->($deaf, 'is a pane emptied while the program runs');
            $remove->($deaf);
            kill 'KILL', $pid;
        }
    }

    # A hook of the user's keeps tmux from running any other hook for now.
    my $queued = $server->start_program(@$exits);
    $server->wait_program(program => $queued, timeout => 10);
    $server->cmd('set-hook', '-g', 'window-renamed', 'run-shell "sleep 2"');
    $server->cmd('rename-window', '-t', $queued->pane_id, 'renamed');
    $other->($queued, '/bin/sh', '-c', 'exit 42');
    eventually(sub { asked($server, $queued, '#{pane_dead_status}') eq '42' },
        'the exit of the replacement');
    $refused->($queued, 'exited while a hook runs');
    $remove->($queued);
    $server->cmd('set-hook', '-gu', 'window-renamed');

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
    $remove->($program);

    # With the program's own command only the process ID differs, and from 3.8
    # tmux names none once the replacement has ended.
    my $again = $server->start_program(
        command => ['/bin/sh', '-c', 'read -r line; exit 42']);
    $server->cmd('respawn-pane', '-k', '-t', $again->pane_id);
    $refused->($again, 'runs the same command', 'terminate');
    $server->cmd('send-keys', '-t', $again->pane_id, 'Enter');
    eventually(sub { asked($server, $again, '#{pane_dead_status}') eq '42' },
        'the exit of the replacement');
    $refused->($again, 'ended after it was noticed', 'terminate');

    # Once a handle is already marked lost, terminate_program must throw
    # StaleReference immediately without running _local_op (zero tmux calls).
    my $sent = 0;
    my $t0   = time;
    $server->cmd('set-hook', '-g', 'after-display-message',
        "run-shell 'sleep 1'");
    my $lost_err;
    try {
        answered(
            sub ($argv, $send) { $sent++; return $send->() },
            sub { $server->terminate_program(program => $again) }
        );
    }
    catch ($caught) { $lost_err = ref $caught }
    my $took = time - $t0;
    $server->cmd('set-hook', '-gu', 'after-display-message');
    T2->is(
        [$lost_err,                    $sent, $took < 0.5],
        ['LibTmux::X::StaleReference', 0,     true],
        'terminate_program on an already-lost handle sends zero tmux commands'
    );
    $remove->($again);

    # The pane is respawned between the check and the command. tmux can name no
    # process for a replacement that has ended.
    for my $case (
        ['capture_program', 'capture-pane', 'exec sleep 120'],
        ['capture_program', 'capture-pane', 'exit 42'],
        ['close_program',   'kill-pane',    'exec sleep 120'],
        ['close_program',   'kill-pane',    'exit 42']
        )
    {
        my ($method, $command, $script) = @$case;
        my $late = $server->start_program(@$exits);
        $server->wait_program(program => $late, timeout => 10);
        my $done;
        my $respawn = sub {
            $other->($late, '/bin/sh', '-c', $script);
            eventually(
                sub { asked($server, $late, '#{pane_dead_status}') eq '42' },
                'the exit of the replacement')
                if $script eq 'exit 42';
        };
        failure(
            sub {
                answered(
                    sub ($argv, $send) {
                        $respawn->() if sends($argv, $command) && !$done++;
                        return $send->();
                    },
                    sub { $server->$method(program => $late) }
                );
            },
            'StaleReference',
"$method refuses a pane respawned with '$script' just before $command"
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

# A terminal interrupts the tmux commands of the library too. Return which of
# these a method sends, and whether each finishes all the same.
sub shielded ($server, $method) {
    my %shielded;
    my $send = \&LibTmux::Transport::run;
    no warnings 'redefine';
    local *LibTmux::Transport::run = sub ($class, %request) {
        for my $name (qw(new-session respawn-pane capture-pane kill-pane)) {
            $shielded{$name} = !!$request{shielded}
                if sends($request{argv}, $name);
        }
        return $class->$send(%request);
    };
    my $result = $server->$method(command => ['/bin/sh', '-c', 'exit 7']);
    $server->close_program(program => $result) if ref $result ne 'HASH';
    return \%shielded;
}

sub shielded_commands ($server) {
    my %created = ('new-session' => true, 'respawn-pane' => true);
    T2->is(
        [map { shielded($server, $_) } qw(start_program run_program)],
        [
            {%created, 'kill-pane'    => false},
            {%created, 'capture-pane' => false, 'kill-pane' => true}
        ],
        'an interrupt does not stop what creates and removes the pane'
    );
}

# A signal handler of the caller's dies while tmux creates or removes a pane.
sub dying_handlers ($server) {
    my $before = holders($server);
    local $SIG{USR1} = sub { die "the handler\n" };
    my @runs  = (command => ['/bin/sleep', '120'], timeout => 0.1);
    my @start = @runs[0, 1];
    for my $case (
        ['start_program', 'new-session',  @start],
        ['start_program', 'respawn-pane', @start],
        ['run_program',   'new-session',  @runs],
        ['run_program',   'respawn-pane', @runs],
        ['run_program',   'kill-pane',    @runs]
        )
    {
        my ($method, $command, @args) = @$case;
        my $told = outcome(
            sub {
                answered(
                    sub ($argv, $send) {
                        my $now = sends($argv, $command);
                        kill USR1 => $$ if $now && $command eq 'kill-pane';
                        my $result = $send->();
                        kill USR1 => $$ if $now && $command ne 'kill-pane';
                        return $result;
                    },
                    sub { $server->$method(@args) }
                );
            }
        );
        T2->is(
            [$told,           holders($server)],
            ["the handler\n", $before],
            "$method leaves no pane when a handler dies at $command"
        );
    }
}

# A signal handler of the caller's dies while the library reads what tmux
# answered, where an error of its own means another thing, or where Perl drops
# the exception.
sub dying_waits ($server) {
    my %place = (
        'a row is decoded' => 'LibTmux::Codec::_unescape',
        'a result is read' => 'LibTmux::ProcessJob::decode_base64',
        'a job is dropped' => 'LibTmux::ProcessJob::DESTROY'
    );
    my $program = $server->start_program(command => ['/bin/sleep', '120']);
    my %call    = (
        wait_program => sub { $server->wait_program(@_, timeout => 20) },
        poll_program => sub { $server->poll_program(@_) },
    );
    for my $name (sort keys %call) {
        for my $where (sort keys %place) {

            # No method without a wait can tell.
            next if $name ne 'wait_program' && $where eq 'a job is dropped';
            my $reached = 0;
            local $SIG{USR1}     = sub { die "the handler\n" };
            local $SIG{__WARN__} = sub { };
            no strict 'refs';
            no warnings 'redefine';
            my $real = \&{$place{$where}};
            local *{$place{$where}} = sub {
                kill USR1 => $$ if ++$reached == 2;
                return $real->(@_);
            };
            my $began = time;
            my $told  = outcome(sub { $call{$name}->(program => $program) });
            T2->is(
                [$told,           time - $began < 10],
                ["the handler\n", true],
                "$name ends when a handler dies as $where"
            );
        }
    }

    # The exit is read by then, and no later look can find the exception.
    $server->terminate_program(program => $program, signal => 'KILL');
    $server->wait_program(program => $program, timeout => 20);
    {
        local $SIG{USR1}     = sub { die "the handler\n" };
        local $SIG{__WARN__} = sub { };
        no warnings 'redefine';
        my $real = \&LibTmux::ProcessJob::DESTROY;
        my $sent = 0;
        local *LibTmux::ProcessJob::DESTROY = sub {
            kill USR1 => $$ unless $sent++;
            return $real->(@_);
        };
        T2->is(
            outcome(sub { $server->wait_program(program => $program) }),
            "the handler\n",
            'wait_program ends when a handler dies as its last job is dropped'
        );
    }
    $server->close_program(program => $program);
}

# A terminal interrupts the process group of a run, and with it what the
# library uses to start tmux.
sub interrupted_group ($server, $root) {
    my $before = holders($server);
    my $ended  = LibTmuxFixture->interrupted(
        sub { holders($server) =~ /sleep 117$/m },
        join("\n",
            'use v5.44; use LibTmux::Server;',
            'my $server = LibTmux::Server->new(',
            '    socket_path => $ARGV[0], executable => $ARGV[1]);',
            '$SIG{INT} = sub { die "interrupted\n" };',
            '$server->run_program(command => ["/bin/sleep", "117"]);'),
        "$root/s",
        LibTmuxFixture->test_tmux
    );
    T2->is(
        [$ended, holders($server)],
        [true,   $before],
        'run_program removes the pane while a terminal interrupts it'
    );
    outcome(sub { $server->cmd('kill-pane', '-t', $_) })
        for holders($server) =~ /^(%[0-9]+) .*sleep 117$/mg;
}

# What the program methods do when somebody else, or a busy tmux, gets between
# their calls. Below tmux 3.7 they refuse, which program.t shows.
LibTmuxFixture->run(
    sub ($server, $root) {
        my $keep = $server->new_session(
            name    => 'keep',
            command => ['/bin/sleep', '600']
        );
        my $version =
            $server->cmd('display-message', '-p', '#{version}')->stdout =~
            s/\n\z//r;
        return T2->pass("no program runs on tmux $version")
            unless $server->at_least($version, '3.7');
        gone_pane($server);
        failed_removal($server);
        cut_answers($server, $keep);
        recorded_process($server, $root, $version);
        respawned($server, $root, $version);
        cancelled_late($server);
        shielded_commands($server);
        dying_handlers($server);
        dying_waits($server);
        interrupted_group($server, $root);
        user_hooks($server, $keep);
        refused_create($server);
        older_daemon($server, $version);
        other_daemons();
    },
    timeout => 5
);
T2->done_testing;
