use v5.44;
use Test2::V1;
use POSIX ();
use LibTmux::Server;
use LibTmuxFixture;

# What the library leaves of the sessions when its tmux command goes away before
# a job that the command set off has ended.
#
# Here the job is a hook's, and the library waits less for the command that
# removes the pane than the job takes.
sub slow_removals ($server, $root, $users) {
    my $start = \&LibTmux::ProcessJob::start;
    no warnings 'redefine';
    local *LibTmux::ProcessJob::start = sub ($class, %args) {
        $args{timeout} = 2 if grep { $_ eq 'kill-pane' } $args{argv}->@*;
        return $class->$start(%args);
    };
    my $came = sub ($what) {
        for (1 .. 1000) {
            return !!unlink "$root/$what" if -e "$root/$what";
            select undef, undef, undef, 0.01;
        }
        return false;
    };
    $server->cmd('set-hook', '-g', 'after-kill-pane',
              "run-shell ': > $root/starts; sleep 4; echo saved;"
            . " : > $root/ends'");

    my $ran;
    try {
        $ran = $server->run_program(
            command => ['/bin/sh', '-c', 'echo ok; exit 7']);
    }
    catch ($error) { $ran = {cleanup_error => "$error"} }
    my @came = $came->('ends');
    unlink "$root/starts";
    select undef, undef, undef, 0.3;
    T2->is(
        [$ran->@{qw(exit_code output cleanup_error)}, @came, $users->()],
        [7, "ok\n", undef, true, ['one', 'two']],
        'a run whose removal sets off a slow hook returns what it knows'
    );

    my $program = $server->start_program(command => ['/bin/sleep', '120']);
    my $pid     = fork // die "fork: $!\n";
    if (!$pid) {
        try { $server->close_program(program => $program) }
        catch ($error) { }
        POSIX::_exit(0);
    }
    @came = $came->('starts');
    kill KILL => $pid;
    waitpid $pid, 0;
    push @came, $came->('ends');
    select undef, undef, undef, 0.3;
    T2->is(
        [@came, $users->()],
        [true,  true, ['one', 'two']],
        'the sessions stay when the caller of a removal is killed'
    );
    $server->cmd('set-hook', '-gu', 'after-kill-pane');
}

# With default Server limits, a slow printing or failing after-set-option hook
# must neither fail a plain run nor end the tmux server on 3.7 to 3.7c.
sub default_limit_hooks ($server, $root, $users) {
    my $default = LibTmux::Server->new(
        socket_path => "$root/s",
        config_file => '/dev/null',
        executable  => LibTmuxFixture->test_tmux
    );
    for my $job ('sleep 2; echo saved', 'sleep 2; exit 1') {
        $server->cmd('set-hook', '-g', 'after-set-option', "run-shell '$job'");
        my $ran;
        try {
            $ran = $default->run_program(
                command => ['/bin/sh', '-c', 'echo ok; exit 7']);
        }
        catch ($error) { $ran = {exit_code => "$error"} }
        select undef, undef, undef, 0.3;
        T2->is(
            [$ran->{exit_code}, $users->()],
            [7,                 ['one', 'two']],
            "default limits survive after-set-option [$job]"
        );
    }
    $server->cmd('set-hook', '-gu', 'after-set-option');
}

# terminate_program has the tmux server run a job. Up to 3.7c tmux ends, with
# every session, when it prints what a job wrote, or that it failed, to a client
# that is gone.
# https://github.com/tmux/tmux/blob/3.7c/cmd-run-shell.c#L78-L105
LibTmuxFixture->run(
    sub ($server, $root) {
        my $users = sub {
            try {
                return [
                    sort split /\n/,
                    $server->cmd('list-sessions', '-F', '#{session_name}')
                        ->stdout
                ];
            }
            catch ($error) { return "$error" }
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
            T2->is(
                [$users->(),     scalar grep { $_ } @ran],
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
        slow_removals($server, $root, $users);
        default_limit_hooks($server, $root, $users);
    },
    timeout => 5
);
T2->done_testing;
