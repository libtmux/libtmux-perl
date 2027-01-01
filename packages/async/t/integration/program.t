use v5.44;
use Test2::V1;
use Scalar::Util qw(blessed);
use POSIX        ();
use IO::Async::Loop::Ppoll;
use LibTmux::Async::Server;
use LibTmuxFixture;
LibTmuxFixture->run(
    sub ($sync, $root) {
        my $keep = $sync->new_session(
            name    => 'keep',
            command => ['/bin/sleep', '120']
        );
        my $loop  = IO::Async::Loop::Ppoll->new;
        my $async = LibTmux::Async::Server->new(
            loop           => $loop,
            socket_path    => "$root/s",
            config_file    => '/dev/null',
            executable     => $ENV{LIBTMUX_TEST_TMUX} // 'tmux',
            timeout        => 5,
            max_concurrent => 2
        );
        my $panes = sub {
            [
                sort split /\n/,
                $sync->cmd('list-panes', '-a', '-F', '#{pane_id}')->stdout
            ]
        };
        my $before = $panes->();

        # On a daemon older than the release the registry names, every
        # program Future fails and the daemon keeps what it had.
        my $version =
            $sync->cmd('display-message', '-p', '#{version}')->stdout =~
            s/\n\z//r;
        if (!$sync->at_least($version, '3.7')) {
            my %calls = LibTmuxFixture->program_calls($sync);
            for my $name (sort keys %calls) {
                my $future = $async->$name($calls{$name}->@*);
                $loop->await($future);
                my ($caught) = $future->failure;
                my $error = blessed($caught) ? $caught->message : 'no failure';
                T2->note(
                    "$name on tmux $version: " . ref($caught) . ": $error");
                T2->ok(
                    scalar(
                        ref($caught) eq 'LibTmux::X::Unsupported'
                            && $error eq
"program-owned needs tmux 3.7 or newer; found $version"
                    ),
                    "an async $name is refused on tmux $version"
                );
            }
            $loop->await($async->close);
            T2->is($panes->(), $before,
                'refused async program runs leave every pane as it was');
            T2->is([map { $_->name } $sync->snapshot->sessions->@*],
                ['keep'], 'the session that existed before the runs survives');
            return;
        }
        my $settle = sub ($done) {
            for (1 .. 200) {
                last if $done->();
                $loop->await($loop->delay_future(after => 0.02));
            }
        };

        # tmux can drop the last output of a program that exits at once, so
        # each program whose output is asserted waits until tmux has drawn it.
        my @drawn = LibTmuxFixture->drawn;

        my $run = $async->run_program(
            command => [
                '/bin/sh', '-c', 'echo last words; "$@"; exit 7', 'sh', @drawn
            ],
            timeout => 10
        );
        $loop->await($run);
        T2->is(
            $run->get,
            {
                exit_code   => 7,
                signal      => undef,
                signal_name => undef,
                output      => "last words\n",
                truncated   => false
            },
            'an async run yields the exit code and the final output'
        );

        # The loop waits for its children with SIGCHLD blocked elsewhere, and
        # would sleep through the end of a tmux command without that.
        my $mask = POSIX::SigSet->new;
        POSIX::sigprocmask(POSIX::SIG_BLOCK(), POSIX::SigSet->new, $mask);
        T2->ok(
            scalar $mask->ismember(POSIX::SIGCHLD()),
            'a start leaves the signal mask the loop has set'
        );

        # A child that writes without a pause: tmux has the exit and does not
        # call the pane dead.
        my @busy;
        for (1 .. 6) {
            my $from  = $loop->time;
            my $flood = $async->run_program(
                command => [
                    '/bin/sh', '-c',
                    'timeout -s KILL 8 yes bg & sleep 0.3; exit 7'
                ],
                timeout => 5
            );
            $loop->await($flood);
            my $got = $flood->is_done ? $flood->get : {};
            push @busy,
                [$got->@{qw(exit_code truncated)}, $loop->time - $from < 4];
        }
        T2->is(
            \@busy,
            [([7, true, true]) x 6],
            'a child that writes without a pause does not hide the exit'
        );

        # The program ends only when input arrives, so the wait is pending
        # while another operation runs on the same loop.
        my $started = $async->start_program(
            command => [
                '/bin/sh', '-c', 'read line; echo "got $line"; "$@"; exit 3',
                'sh',      @drawn
            ]
        );
        $loop->await($started);
        my $program = $started->get;
        my $wait    = $async->wait_program(program => $program, timeout => 10);
        my $input   = $async->send_text(
            pane  => $program->pane_id,
            text  => 'hello',
            enter => true
        );
        $loop->await($input);
        $loop->await($wait);
        T2->is($wait->get->{exit_code},
            3, 'input sent during a pending wait lets the program end');
        my $screen = $async->capture_program(program => $program);
        $loop->await($screen);
        T2->like(
            $screen->get->{output},
            qr/^got hello\n\z/m,
            'async capture reads what the program printed'
        );
        $loop->await($async->close_program(program => $program));

        # What the caller's own code throws is not a failed start.
        for my $when (qw(on_done on_ready)) {
            my $risky = $async->start_program(command => ['/bin/sleep', '120']);
            $risky->$when(sub { die "the caller's own error\n" });
            my $thrown = '';
            for (1 .. 200) {
                try { $loop->loop_once(0.05) }
                catch ($error) { $thrown .= $error }
                last if $risky->is_ready;
            }
            $loop->await($loop->delay_future(after => 0.3));
            T2->is(
                $thrown,
                "the caller's own error\n",
                "the loop throws what an $when callback of a start throws"
            );
            my $kept = $async->poll_program(program => $risky->get);
            $loop->await($kept);
            T2->is([$kept->failure, $kept->is_done && $kept->get],
                [undef], 'and the program it started runs on');
            $loop->await($async->close_program(program => $risky->get));
        }

        # A child of the program holds its terminal when it has ended.
        my $left = $async->run_program(
            command => [
                '/bin/sh', '-c',
                '(trap "" HUP; exec timeout 3 yes) & sleep 0.1; exit 7'
            ],
            timeout => 2
        );
        $loop->await($left);
        T2->is($left->is_done && $left->get->{exit_code},
            7, 'an async run reports the exit of a program that left a child')
            or T2->diag($left->failure);

        # tmux has the exit, and its answers say the terminal is still open.
        # Return the exit, whether the wait read again, and whether it ended
        # long before a timeout of 20 seconds.
        my $known = sub ($hook, %args) {
            my $program =
                $sync->start_program(command => ['/bin/sh', '-c', 'exit 7']);
            $sync->wait_program(program => $program, timeout => 10);
            my $submit = \&LibTmux::Async::Server::_submit;
            my $reads  = 0;
            my $from   = time;
            no warnings 'redefine';
            local *LibTmux::Async::Server::_submit = sub ($self, $name, %to) {
                $hook->($program, ++$reads);
                my $read = $self->$submit($name, %to);
                $read->on_done(sub ($exit) { $to{-closed}->$* = false });
                return $read;
            };
            my $wait = $async->wait_program(program => $program, %args);
            $loop->await($wait);
            my $early = time - $from < 10;
            $sync->close_program(program => $program);
            return [
                $wait->is_done ? $wait->get->{exit_code} : $wait->failure,
                $reads > 1, $early
            ];
        };
        my $nothing = sub ($program, $reads) { };
        T2->is(
            $known->($nothing, timeout => 20),
            [7, true, true],
            'an async wait gives the output time and then reports the exit'
        );
        T2->is($known->($nothing, timeout => 0.45)->[0],
            7, 'an async wait whose time is over reports the exit it knows');
        my $kill = sub ($program, $reads) {
            $sync->kill_pane(pane => $program->pane_id) if $reads == 2;
        };
        T2->is(
            $known->($kill, timeout => 20),
            [7, true, true],
            'and so does one whose pane is gone at the next read'
        );

        my $slow = $async->run_program(
            command => ['/bin/sleep', '120'],
            timeout => 0.2
        );
        $loop->await($slow);
        my ($late) = $slow->failure;
        T2->ok(
            blessed($late) && $late->isa('LibTmux::X::Timeout'),
            'an async run past its timeout fails with Timeout'
        );
        T2->is($panes->(), $before,
            'async runs remove their panes, after a timeout too');

        my $sleeper = $async->start_program(
            command => ['/bin/sleep', '120'],
            session => $keep
        );
        $loop->await($sleeper);
        my $ended = $async->wait_program(program => $sleeper->get);
        $loop->await($async->terminate_program(program => $sleeper->get));
        $loop->await($ended);
        T2->is(
            [$ended->get->@{qw(exit_code signal signal_name)}],
            [undef, 15, 'TERM'],
            'an async wait reports the signal that ended the program'
        );
        $loop->await($async->close_program(program => $sleeper->get));

        my $cancelled = $async->run_program(
            command => [
                '/bin/sh',                    '-c',
                'touch "$1"; exec sleep 120', 'sh',
                "$root/started"
            ]
        );
        $settle->(sub { -e "$root/started" });

        # A later round trip on the loop follows the start's completion.
        $loop->await($async->snapshot);
        $cancelled->cancel;
        $settle->(sub { $panes->()->@* == $before->@* });
        T2->is($panes->(), $before,
            'cancelling a started run removes its pane');

        # The loop is stepped by hand, so the cancel lands after tmux made
        # the pane and before the start told it to run the program.
        my $early = $async->start_program(
            command => ['/bin/sh', '-c', 'touch "$1"', 'sh', "$root/early"]);
        $loop->loop_once(0.05)
            until $early->is_ready || $panes->()->@* > $before->@*;
        T2->ok(!$early->is_ready, 'the start is cancelled while it runs');
        $early->cancel;
        $settle->(sub { $panes->()->@* == $before->@* });
        T2->is($panes->(), $before,
            'cancelling a start removes the pane it had created');
        T2->ok(!-e "$root/early",
            'a start cancelled before the program ran never runs it');

        # The start is done and its caller has not been told yet.
        my $untold = $async->start_program(command => ['/bin/sleep', '120']);
        my $id     = $async->{next_id};
        my $told;
        $async->{kept}{$id}->on_ready(
            sub ($work) {
                $told = $untold->is_ready;
                $untold->cancel;
            }
        );
        $settle->(sub { defined $told });
        T2->ok(!$told, 'the caller does not know of its program yet');
        $settle->(sub { $panes->()->@* == $before->@* });
        T2->is($panes->(), $before, 'cancelling the start then removes it');

        # Two commands at a time and one waiting: whatever a run sends after
        # its start finds the queue full.
        my $tight = LibTmux::Async::Server->new(
            loop           => $loop,
            socket_path    => "$root/s",
            config_file    => '/dev/null',
            executable     => $ENV{LIBTMUX_TEST_TMUX} // 'tmux',
            timeout        => 5,
            max_concurrent => 2,
            max_queue      => 1
        );
        my $fill = sub ($channel) {
            [map { $tight->cmd('wait-for', $channel) } 1 .. 5]
        };
        my $refused = sub ($futures) {
            scalar grep {
                $_->is_failed
                    && ref(($_->failure)[0]) eq 'LibTmux::Async::X::QueueFull'
            } @$futures;
        };
        my $release = sub ($channel, $futures) {
            $sync->cmd('wait-for', '-S', $channel) for 1 .. 3;
            $loop->await(Future->wait_all(@$futures));
        };

        my $full = $tight->run_program(command => ['/bin/sleep', '120']);
        $settle->(sub { $panes->()->@* > $before->@* });
        $loop->await($loop->delay_future(after => 0.3));
        my $filled = $fill->('cancel');
        $full->cancel;
        T2->ok($refused->($filled) >= 2, 'the queue is full at the cancel');
        $release->('cancel', $filled);
        $settle->(sub { $panes->()->@* == $before->@* });
        T2->is($panes->(), $before,
            'a full queue does not keep a cancelled run from its removal');

        # The queue fills up just before the run sends the command.
        for my $step (qw(poll_program capture_program)) {
            my $submit = \&LibTmux::Async::Server::_submit;
            my $crowd;
            no warnings 'redefine';
            local *LibTmux::Async::Server::_submit = sub ($self, $name, %to) {
                $crowd //= $fill->($step) if $name eq $step;
                return $self->$submit($name, %to);
            };
            my $busy =
                $tight->run_program(command => ['/bin/true'], timeout => 20);
            $settle->(sub { $crowd });
            T2->ok(
                !$busy->is_ready && $refused->($crowd) >= 2,
                "the queue is full at $step, and the run waits"
            );
            $release->($step, $crowd);
            $loop->await($busy);
            T2->ok($busy->is_done, 'the full queue does not make it fail')
                or T2->diag($busy->failure);
            T2->is($panes->(), $before, 'its pane is removed');
        }
        $loop->await($tight->close);

        # A terminal interrupts the process group of a run, and with it what
        # the library uses to start tmux.
        my $ended = LibTmuxFixture->interrupted(
            sub { $panes->()->@* > $before->@* },
            join("\n",
                'use v5.44; use IO::Async::Loop::Ppoll;',
                'use LibTmux::Async::Server;',
                'my $loop = IO::Async::Loop::Ppoll->new;',
                'my $server = LibTmux::Async::Server->new(loop => $loop,',
                '    socket_path => $ARGV[0], executable => $ARGV[1]);',
                'my $run = $server->run_program(',
                '    command => ["/bin/sleep", "120"]);',
                '$loop->watch_signal(INT => sub { $run->cancel });',
                '$loop->await($run); $loop->await($server->close);'),
            "$root/s",
            LibTmuxFixture->test_tmux
        );
        T2->is(
            [$ended, $panes->()],
            [true,   $before],
            'a run is removed while a terminal interrupts its process group'
        );

        my $open = $async->run_program(
            command => [
                '/bin/sh',                    '-c',
                'touch "$1"; exec sleep 120', 'sh',
                "$root/open"
            ]
        );
        $settle->(sub { -e "$root/open" });
        $loop->await($async->snapshot);
        my $closed = $async->close;
        $loop->await($closed);
        T2->ok($closed->is_done, 'facade close proves owned job cleanup');
        T2->is($panes->(), $before,
            'closing the facade during a run removes its pane first');
        T2->is([map { $_->name } $sync->snapshot->sessions->@*],
            ['keep'], 'the session that existed before the runs survives');
    },
    timeout => 5
);
T2->done_testing;
