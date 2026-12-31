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
                    "program-owned needs tmux 3.6 or newer; found $version"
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
            unless $server->at_least($version, '3.6');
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

        # tmux's own exec of a missing program exits with 1 and prints
        # nothing. tmux can drop the last output of a program that exits at
        # once, so the reason is read from the first run that kept it.
        for my $argv (['/nonexistent/program', 'x'], ['/nonexistent/program']) {
            my ($missing, $reason);
            for (1 .. 5) {
                $missing = $server->run_program(command => $argv);
                $reason  = $missing->{output};
                last if length $reason;
            }
            T2->is(
                [$missing->{exit_code}, $reason],
                [127, "/nonexistent/program: No such file or directory\n"],
                'a missing program of '
                    . @$argv
                    . ' arguments exits with 127 and prints why'
            );
        }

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
    }
);
T2->done_testing;
