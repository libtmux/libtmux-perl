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

# What capture-pane -p -J renders for VT sequences, Unicode, whitespace and
# byte truncation.
sub vt_and_unicode ($server) {
    my @cases = (
        ['sgr',      'printf "\033[31mred\033[0m\n"',  "red\n"],
        ['osc',      'printf "\033]0;TITLE\007ok\n"',  "ok\n"],
        ['dcs',      'printf "\033P0;test\033\\ok\n"', "ok\n"],
        ['cr',       'printf "old\rnew\n"',            "new\n"],
        ['bad_utf8', 'printf "a\377b\n"',              "a\xef\xbf\xbdb\n"],
        [
            'cjk',
            'printf "\346\227\245\346\234\254\n"',
            "\xe6\x97\xa5\xe6\x9c\xac\n"
        ],
        ['combining', 'printf "e\314\201\n"', "e\xcc\x81\n"],
        ['tab',       'printf "a\tb\n"',      "a\tb\n"],
        ['trailing',  'printf "hi   \n"',     "hi   \n"],
        ['wrap',      'printf "%0100d\n" 1', ('0' x 99) . "1\n"],
    );
    for my $case (@cases) {
        my ($name, $script, $want) = @$case;
        my $run = ran($server, "$script; \"\$@\"", width => 80, height => 24);
        T2->is($run->{output}, $want, "capture renders $name as documented");
    }
    my $cut = ran(
        $server,
        'printf "x\346\227\245\n"; "$@"',
        width     => 80,
        height    => 24,
        max_bytes => 3
    );
    T2->is(
        [$cut->@{qw(output truncated)}],
        ["\n", true],
        'max_bytes drops leading UTF-8 continuation bytes when cutting mid-line'
    );
}

# Which rows of a program a run returns, and whether it says that some are gone.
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
        $counts = $server->at_least($version, '3.8');
        missing_rows($server);
        shrunk_history($server);
        rows_like_a_record($server);
        vt_and_unicode($server);
    },
    timeout => 5
);
T2->done_testing;
