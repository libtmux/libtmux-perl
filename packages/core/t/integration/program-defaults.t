use v5.44;
use Test2::V1;
use POSIX qw(SIG_BLOCK SIG_SETMASK SIGCHLD);
use LibTmux::Server;
use LibTmuxFixture;

# With default Server limits (omitted or undef), a slow printing or failing
# after-set-option hook must neither fail a plain run nor end the tmux server
# on 3.7 to 3.7c. A blocked SIGCHLD in the caller must not leak into a newly
# started tmux daemon either.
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
        for my $case (['omitted', []],
            ['undef', [timeout => undef, max_output => undef]])
        {
            my ($label, $opts) = @$case;
            my $default = LibTmux::Server->new(
                socket_path => "$root/s",
                config_file => '/dev/null',
                executable  => LibTmuxFixture->test_tmux,
                @$opts
            );
            my $job =
                $label eq 'omitted'
                ? 'sleep 1.8; echo saved'
                : 'sleep 1.8; exit 1';
            $server->cmd('set-hook', '-g', 'after-set-option',
                "run-shell '$job'");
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
                "default ($label) limits survive after-set-option [$job]"
            );
        }
        $server->cmd('set-hook', '-gu', 'after-set-option');

        my $old = POSIX::SigSet->new;
        POSIX::sigprocmask(SIG_BLOCK, POSIX::SigSet->new(SIGCHLD), $old);
        my $fresh = LibTmux::Server->new(
            socket_path => "$root/chld",
            config_file => '/dev/null',
            executable  => LibTmuxFixture->test_tmux,
            timeout     => 5
        );
        my $ran;
        try {
            $ran = $fresh->run_program(
                command => ['/bin/sh', '-c', 'echo ok; exit 7'],
                timeout => 5
            );
        }
        catch ($error) { $ran = {exit_code => "$error"} }
        try { $fresh->kill_server } catch ($ignored) {
        }
        POSIX::sigprocmask(SIG_SETMASK, $old);
        T2->is($ran->{exit_code}, 7,
            'fresh daemon started with SIGCHLD blocked still reaps pane exit');
    },
    timeout => 5
);
T2->done_testing;
