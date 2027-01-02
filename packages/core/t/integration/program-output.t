use v5.44;
use Test2::V1;
use LibTmuxFixture;

my @drawn = LibTmuxFixture->drawn;

# What a run returns, or the failure it throws.
sub ran ($server, $script, @options) {
    try {
        return $server->run_program(
            command => ['/bin/sh', '-c', $script, 'sh', @drawn],
            timeout => 10,
            @options
        );
    }
    catch ($error) { return {exit_code => "$error", output => ''} }
}

# A child of the program can hold its terminal when it has ended. Each child
# here ends by itself.
sub left_children ($server) {
    my @exits;
    for my $child ((['sleep 3', 'seq 1 5000'], ['yes', 'sleep 0.1']) x 3) {
        my ($left, $then) = @$child;
        my $script = "(trap '' HUP; exec timeout 3 $left) & $then; exit 7";
        push @exits, ran($server, $script, timeout => 2)->{exit_code};
    }
    T2->is(
        \@exits,
        [(7) x 6],
        'a child that holds the terminal does not hide the exit'
    );
}

# A child that writes without a pause. While the terminal holds bytes tmux has
# the exit and does not call the pane dead. Each child ends by itself. One that
# pauses on a busy machine as the program ends loses its terminal, so not every
# run has to miss rows.
sub busy_children ($server) {
    my (@exits, $truncated);
    for (1 .. 6) {
        my $run = ran(
            $server,
            'timeout -s KILL 8 yes bg & sleep 0.3; exit 7',
            timeout => 5
        );
        push @exits, $run->{exit_code};
        $truncated ||= $run->{truncated};
    }
    T2->is(
        \@exits,
        [(7) x 6],
        'a child that writes without a pause does not hide the exit'
    );
    T2->ok($truncated, 'and the output is said to miss rows');

    # The limit is far off, so that a busy machine does not come near it.
    my $from = time;
    my $run  = ran(
        $server,
        'timeout -s KILL 60 yes bg & sleep 0.3; exit 7',
        timeout => 50
    );
    T2->is([$run->{exit_code}, time - $from < 30],
        [7, true], 'and a wait does not need its limit');
}

# A child draws one row again and again, so no row is dropped. Return the exit,
# the output, whether it is said to be cut, and whether tmux left the terminal
# open.
sub painted ($server, $mark) {
    unlink $mark;
    my $paint = '$_ = "x\r" x 4096; syswrite STDOUT, $_; '
        . 'open F, ">", shift; syswrite STDOUT, $_ while 1';
    my $script = 'echo hi; timeout -s KILL 8 "$@" & '
        . 'until test -e "$0"; do sleep 0.05; done; exit 7';
    my $program = $server->start_program(
        command => ['/bin/sh', '-c', $script, $mark, $^X, '-e', $paint, $mark]);
    my $open = sub {
        $server->cmd('display-message', '-p', '-t', $program->pane_id,
            '#{pane_dead}')->stdout eq "0\n";
    };
    my $exit   = $server->wait_program(program => $program, timeout => 5);
    my $before = $open->();
    my $screen = $server->capture_program(program => $program);
    my $after  = $open->();
    $server->close_program(program => $program);
    return ($before && $after,
        [$exit->{exit_code}, $screen->@{qw(output truncated)}]);
}

sub open_output ($server, $root) {
    my ($open, $run);
    for (1 .. 10) {
        ($open, $run) = painted($server, "$root/painted");
        last if $open;
    }
    T2->is(
        [$open, $run],
        [true,  [7, "hi\nx\n", true]],
        'the output of a terminal that tmux has not read empty is cut'
    );
}

# tmux has the exit, and its answers say the terminal is still open. The hook
# is called before each read. Return the exit, whether the wait read again, and
# whether it ended long before a timeout of 20 seconds.
sub open_terminal ($server, $options, $hook = sub ($program, $reads) { }) {
    my $program =
        $server->start_program(command => ['/bin/sh', '-c', 'exit 7']);
    $server->wait_program(program => $program, timeout => 10);
    my $send  = \&LibTmux::Transport::run;
    my $reads = 0;
    my $from  = time;
    my $exit;
    {
        no warnings 'redefine';
        local *LibTmux::Transport::run = sub ($class, %request) {
            $hook->($program, ++$reads);
            my $result = $class->$send(%request);
            my $stdout = $result->stdout =~ s/\t1\t7\t\t/\t0\t7\t\t/r;
            return bless {%$result, stdout => $stdout}, ref $result;
        };
        try {
            $exit = $server->wait_program(program => $program, @$options)
                ->{exit_code};
        }
        catch ($error) { $exit = "$error" }
    }
    my $early = time - $from < 10;
    $server->close_program(program => $program);
    return [$exit, $reads > 1, $early];
}

sub known_exit ($server) {
    T2->is(
        open_terminal($server, [timeout => 20]),
        [7, true, true],
        'a wait gives the output time and then reports the exit'
    );
    T2->is(open_terminal($server, [timeout => 0.01])->[0],
        7, 'a wait whose time is over reports the exit it knows');
    my $pane = sub ($program, $reads) {
        $server->kill_pane(pane => $program->pane_id) if $reads == 2;
    };
    T2->is(
        open_terminal($server, [timeout => 20], $pane),
        [7, true, true],
        'and so does one whose pane is gone at the next read'
    );
}

# What a wait says about the exit, and a run about the output, of a program that
# leaves its terminal open. program-rows.t has the rows that go missing.
LibTmuxFixture->run(
    sub ($server, $root) {
        $server->new_session(
            name    => 'keep',
            command => ['/bin/sleep', '600']
        );
        my $version =
            $server->cmd('display-message', '-p', '#{version}')->stdout =~
            s/\n\z//r;
        return T2->pass("no program runs on tmux $version")
            unless $server->at_least($version, '3.7');
        left_children($server);
        busy_children($server);
        open_output($server, $root);
        known_exit($server);
    },
    timeout => 5
);
T2->done_testing;
