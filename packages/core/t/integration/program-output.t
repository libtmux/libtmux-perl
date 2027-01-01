use v5.44;
use Test2::V1;
use LibTmuxFixture;

# What a run returns, or the failure it throws.
sub ran ($server, $script, @options) {
    try {
        return $server->run_program(
            command => ['/bin/sh', '-c', $script],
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

# tmux has the exit, and its answers say the terminal is still open. The hook
# is called before each read.
sub open_terminal ($server, $options, $hook = sub ($program, $reads) { }) {
    my $program =
        $server->start_program(command => ['/bin/sh', '-c', 'exit 7']);
    $server->wait_program(program => $program, timeout => 10);
    my $send  = \&LibTmux::Transport::run;
    my $reads = 0;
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
    $server->close_program(program => $program);
    return [$exit, $reads > 1];
}

sub known_exit ($server) {
    T2->is(open_terminal($server, []),
        [7, true], 'a wait gives the output time and then reports the exit');
    T2->is(open_terminal($server, [timeout => 0.3])->[0],
        7, 'a wait whose time is over reports the exit it knows');
    my $pane = sub ($program, $reads) {
        $server->kill_pane(pane => $program->pane_id) if $reads == 2;
    };
    T2->is(open_terminal($server, [], $pane),
        [7, true], 'and so does one whose pane is gone at the next read');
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
        left_children($server);
        known_exit($server);
    },
    timeout => 5
);
T2->done_testing;
