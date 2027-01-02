use v5.44;
use Test2::V1;
use IO::Async::Loop::Ppoll;
use LibTmux::Async::Server;
use LibTmuxFixture;

# With default Async::Server limits, a slow printing or failing
# after-set-option hook must neither fail a plain run nor end the tmux server.
LibTmuxFixture->run(
    sub ($sync, $root) {
        $sync->new_session(name => 'one', command => ['/bin/sleep', '600']);
        my $version =
            $sync->cmd('display-message', '-p', '#{version}')->stdout =~
            s/\n\z//r;
        return T2->pass("no program runs on tmux $version")
            unless $sync->at_least($version, '3.7');
        my $loop  = IO::Async::Loop::Ppoll->new;
        my $panes = sub {
            try { return $sync->cmd('list-panes', '-a')->stdout }
            catch ($error) { return "$error" }
        };
        my $before = $panes->();
        my $async  = LibTmux::Async::Server->new(
            loop        => $loop,
            socket_path => "$root/s",
            config_file => '/dev/null',
            executable  => LibTmuxFixture->test_tmux
        );
        for my $job ('sleep 1.8; echo saved', 'sleep 1.8; exit 1') {
            $sync->cmd('set-hook', '-g', 'after-set-option',
                "run-shell '$job'");
            my $run = $loop->await(
                $async->run_program(
                    command => ['/bin/sh', '-c', 'echo ok; exit 7']
                )
            );
            $loop->await($loop->delay_future(after => 0.3));
            my $exit =
                $run->is_done ? $run->get->{exit_code} : scalar $run->failure;
            T2->is(
                [$exit, $panes->()],
                [7,     $before],
                "default async limits survive after-set-option [$job]"
            );
        }
        $loop->await($async->close);
        $sync->cmd('set-hook', '-gu', 'after-set-option');

        # After IO::Async::Loop::Ppoll runs (leaving SIGCHLD blocked), a sync
        # LibTmux::Server starting a fresh daemon must still reap pane exits.
        my $fresh = LibTmux::Server->new(
            socket_path => "$root/after-async",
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
        T2->is($ran->{exit_code}, 7,
            'sync daemon started after Async::Server still reaps pane exit');
    },
    timeout => 5
);
T2->done_testing;
