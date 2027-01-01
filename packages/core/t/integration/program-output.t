use v5.44;
use Test2::V1;
use JSON::PP ();
use LibTmuxFixture;

my $json  = JSON::PP->new->canonical->allow_nonref;
my @drawn = LibTmuxFixture->drawn;
my $counts;    # Whether tmux counts the rows its history drops.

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
# the exit and does not call the pane dead. Each child ends by itself.
sub busy_children ($server) {
    my @runs;
    for (1 .. 6) {
        my $from = time;
        my $run  = ran(
            $server,
            'timeout -s KILL 8 yes bg & sleep 0.3; exit 7',
            timeout => 5
        );
        push @runs, [$run->@{qw(exit_code truncated)}, time - $from < 4];
    }
    T2->is(
        \@runs,
        [([7, true, true]) x 6],
        'a child that writes without a pause does not hide the exit'
    );

    # One row, drawn again and again, so no row is dropped.
    my $paint = q($_ = "x\r" x 4096; syswrite STDOUT, $_ while 1);
    my $run   = ran(
        $server,
        "echo hi; timeout -s KILL 8 $^X -e '$paint' & sleep 0.3; exit 7",
        timeout => 5
    );
    T2->is(
        [$run->@{qw(exit_code output truncated)}],
        [7, "hi\nx\n", true],
        'and the output is said to be open'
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

# The first row, the number of rows, and whether the run says some are missing.
sub rows ($server, $script, @options) {
    my $run  = ran($server, "$script; \"\$@\"", @options);
    my @rows = split /\n/, $run->{output};
    return [substr($rows[0] // '', 0, 4), scalar @rows, $run->{truncated}];
}

sub missing_rows ($server) {
    my $wide = 'for i in $(seq 101 160); do printf "%03d%0397d\n" $i 0; done';
    my $part = rows($server, $wide, lines => 50);
    T2->ok(
        scalar(
            $part->[0] =~ /\A1[0-9][0-9]0\z/ && $part->[1] < 50 && $part->[2]
        ),
        'rows above a capture that starts inside a long line are told'
    ) or T2->diag($json->encode($part));
    T2->is(
        rows($server, $wide),
        ['1010', 60, false],
        'and long lines that are all there are whole'
    );
    my $covered = rows($server,
        'seq 101 200; printf "\033[?1049h\033[H"; echo alternate');
    T2->ok($covered->[2], 'rows that the alternate screen covers are told')
        or T2->diag($json->encode($covered));
    T2->is(
        rows($server, 'seq 101 200; printf "\033[?1049h\033[?1049l"'),
        ['101', 100, false],
        'and are there again when the program has left that screen'
    );

    # tmux drops the oldest rows of a full history. Only from 3.8 does it tell
    # one that is nearly full from one that dropped some.
    $server->cmd('set-option', '-g', 'history-limit', '50');
    my $lost = rows($server, 'seq 1 200', lines => 1000);
    T2->ok(
        scalar($lost->[1] < 200 && $lost->[2]),
        'rows that tmux dropped are told'
    ) or T2->diag($json->encode($lost));
    T2->is(
        rows($server, 'seq 1 60', lines => 1000),
        ['1', 60, false],
        'and a history that lost none is whole'
    );
    T2->is(
        rows($server, 'seq 1 72', lines => 1000),
        ['1', 72, $counts ? false : true],
        'one that is nearly full is whole where tmux counts the rows'
    );
    $server->cmd('set-option', '-gu', 'history-limit');
}

# A program prints rows and runs on. Return whether its capture says some are
# missing, before and after another client did something to its pane.
sub changed ($server, $limit, $rows, $change) {
    $server->cmd('set-option', '-g', 'history-limit', $limit);
    my $script  = "$rows; echo end; exec sleep 60";
    my $program = $server->start_program(
        width   => 80,
        height  => 24,
        command => ['/bin/sh', '-c', $script]
    );
    my $screen;
    for (1 .. 500) {
        $screen = $server->capture_program(program => $program);
        last if $screen->{output} =~ /^end$/m;
        select undef, undef, undef, 0.02;
    }
    $server->cmd(map { $_ eq 'PANE' ? $program->pane_id : $_ } @$change);
    my $then = $server->capture_program(program => $program);
    $server->terminate_program(program => $program, signal => 'KILL');
    $server->close_program(program => $program);
    $server->cmd('set-option', '-gu', 'history-limit');
    return [map { $_->{truncated} } $screen, $then];
}

sub shrunk_history ($server) {
    my $wide   = 'for i in $(seq 60); do printf "%0100d\n" $i; done';
    my $resize = sub (@size) { ['resize-window', '-t', 'PANE', @size] };
    T2->is(
        changed($server, 50, 'seq 200', $resize->('-y', 40)),
        [true, true],
        'rows dropped before the pane got taller are told'
    );
    T2->is(
        changed($server, 50, $wide, $resize->('-x', 200)),
        [true, true],
        'rows dropped before the pane got wider are told'
    );
    T2->is(
        changed(
            $server,   50,
            'seq 200', ['set-option', '-g', 'history-limit', 2000]
        ),
        [true, true],
        'rows dropped before the limit was raised are told'
    );
    T2->is(
        changed($server, 2000, 'seq 100', $resize->('-y', 50)),
        [false, false],
        'and a pane that only got taller is whole'
    );
    T2->is(
        changed($server, 2000, 'seq 10', $resize->('-x', 200, '-y', 50)),
        [false, false],
        'and so is one from which no row ever scrolled'
    );
    T2->is(
        changed($server, 2000, 'seq 100', ['clear-history', '-t', 'PANE']),
        [false, $counts ? true : false],
        'a history that somebody cleared is told where tmux counts that'
    );
}

# What tmux says about the rows is cut off once, and the program's own last
# rows look like it.
sub rows_like_a_record ($server) {
    my $text = "0\t2000\t0\t9\n0\t2000\t1\t24\t9\n";
    my $send = \&LibTmux::Transport::run;
    my $cut;
    no warnings 'redefine';
    local *LibTmux::Transport::run = sub ($class, %request) {
        my $result = $class->$send(%request);
        return $result
            if $cut || !grep { $_ eq 'capture-pane' } $request{argv}->@*;
        $cut = true;
        my $stdout = $result->stdout =~ s/\t[^\n]*\n\z/\t\n/r;
        return bless {%$result, stdout => $stdout}, ref $result;
    };
    my $run = ran($server, qq(printf "$text"; "\$@"));
    T2->is(
        [$run->@{qw(output truncated)}, $cut],
        [$text, false, true],
        'rows that look like a record of tmux stay in the output'
    );
}

LibTmuxFixture->run(
    sub ($server, $root) {
        $server->new_session(
            name    => 'keep',
            command => ['/bin/sleep', '120']
        );
        my $version =
            $server->cmd('display-message', '-p', '#{version}')->stdout =~
            s/\n\z//r;
        return T2->pass("no program runs on tmux $version")
            unless $server->at_least($version, '3.7');
        $counts = $server->at_least($version, '3.8');
        left_children($server);
        busy_children($server);
        known_exit($server);
        missing_rows($server);
        shrunk_history($server);
        rows_like_a_record($server);
    },
    timeout => 5
);
T2->done_testing;
