use v5.44;
use Test2::V1;
use IO::Async::Loop::Ppoll;
use LibTmux::Async::Server;
use LibTmuxFixture;

# As the test of this name in the core: a user's pipe-pane starts to read after
# the program has ended.
LibTmuxFixture->run(
    sub ($sync, $root) {
        $sync->new_session(
            name    => 'keep',
            command => ['/bin/sleep', '120']
        );
        my $version =
            $sync->cmd('display-message', '-p', '#{version}')->stdout =~
            s/\n\z//r;
        return T2->pass("no program runs on tmux $version")
            unless $sync->at_least($version, '3.7');
        my $loop  = IO::Async::Loop::Ppoll->new;
        my $async = LibTmux::Async::Server->new(
            loop        => $loop,
            socket_path => "$root/s",
            config_file => '/dev/null',
            executable  => LibTmuxFixture->test_tmux,
            timeout     => 5
        );
        my $log = "$root/run";
        $sync->cmd('set-hook', '-g', 'after-new-session',
            'pipe-pane "' . LibTmuxFixture->late_reader($log) . '"');
        my $run;
        my $limits = LibTmuxFixture->limited(
            sub {
                $run = $async->run_program(
                    command => LibTmuxFixture->piped_program($log),
                    timeout => 20
                );
                $loop->await($run);
            }
        );
        my $exit = $run->is_done ? $run->get->{exit_code} : $run->failure;
        T2->is(
            [$exit, LibTmuxFixture->logged($log), $limits],
            [7,     LibTmuxFixture->PIPED_ROWS,   'limited'],
            'an async run lets the pipe of a hook write its whole log'
        );

        my $plain = LibTmuxFixture->limited(
            sub {
                $loop->await(
                    $async->run_program(command => ['/bin/sh', '-c', 'exit 7'])
                );
            }
        );
        T2->is($plain, 'unlimited',
            'an async run without a limit gives up on a pipe after a time');
        $loop->await($async->close);
    },
    timeout => 5
);
T2->done_testing;
