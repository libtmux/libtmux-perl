use v5.44;
use Test2::V1;
use POSIX ();
use LibTmux::Server;
use LibTmuxFixture;

# terminate_program has the tmux server run a job. Up to 3.7c tmux ends, with
# every session, when it prints what a job wrote, or that it failed, to a client
# that is gone.
# https://github.com/tmux/tmux/blob/3.7c/cmd-run-shell.c#L78-L105
LibTmuxFixture->run(
    sub ($server, $root) {
        my $users = sub {
            [
                sort split /\n/,
                $server->cmd('list-sessions', '-F', '#{session_name}')->stdout
            ]
        };
        $server->new_session(
            name    => $_,
            command => ['/bin/sleep', '600']
        ) for qw(one two);
        my $version =
            $server->cmd('display-message', '-p', '#{version}')->stdout =~
            s/\n\z//r;
        return T2->pass("no program runs on tmux $version")
            unless $server->at_least($version, '3.7');
        my $program = $server->start_program(
            command => ['/bin/sleep', '120'],
            session => $server->snapshot->sessions->first
        );
        my @signal = (program => $program, signal => 'CONT');

        my $came = LibTmuxFixture->job_readlink($server, $root,
            'sleep 0.7; command -p readlink "$@"');
        my $hasty = LibTmux::Server->new(
            socket_path => "$root/s",
            config_file => '/dev/null',
            executable  => LibTmuxFixture->test_tmux,
            timeout     => 0.5
        );
        my %end = (
            'a deadline' => sub {
                try { $hasty->terminate_program(@signal) }
                catch ($error) { }
                return $came->('starts');
            },
            'the end of the calling process' => sub {
                my $pid = fork // die "fork: $!\n";
                if (!$pid) {
                    try { $server->terminate_program(@signal) }
                    catch ($error) { }
                    POSIX::_exit(0);
                }
                my $ran = $came->('starts');
                kill KILL => $pid;
                waitpid $pid, 0;
                return $ran;
            }
        );
        for my $kind (sort keys %end) {
            my @ran = map { $end{$kind}->() && $came->('ends') } 1 .. 3;
            select undef, undef, undef, 0.2;
            my $left;
            try { $left = $users->() }
            catch ($error) { $left = "$error" }
            T2->is(
                [$left,          scalar grep { $_ } @ran],
                [['one', 'two'], 3],
                "the sessions stay when $kind ends the client of a job"
            );
        }

        # As for a daemon in another container.
        LibTmuxFixture->job_readlink($server, $root, 'echo "pid:[1]"');
        my $refusal;
        try { $server->terminate_program(program => $program) }
        catch ($error) { $refusal = ref $error }
        T2->is(
            [$refusal, $server->poll_program(program => $program)],
            ['LibTmux::X::Transport', undef],
            'a server whose job sees another PID namespace is refused'
        );
        LibTmuxFixture->job_readlink($server, $root,
            'command -p readlink "$@"');
        T2->ok(
            $server->terminate_program(program => $program),
            'and the program of one that sees ours is signalled'
        );
        $server->close_program(program => $program);
    },
    timeout => 5
);
T2->done_testing;
