use v5.44;
use Test2::V1;
use IO::Async::Loop::Ppoll;
use LibTmux::Async::Server;
use LibTmuxFixture;

# As the test of this name in the core: the client of a job ends before the job
# does, here for a deadline, a cancelled Future and a closed facade.
LibTmuxFixture->run(
    sub ($sync, $root) {
        $sync->new_session(name => $_, command => ['/bin/sleep', '600'])
            for qw(one two);
        my $version =
            $sync->cmd('display-message', '-p', '#{version}')->stdout =~
            s/\n\z//r;
        return T2->pass("no program runs on tmux $version")
            unless $sync->at_least($version, '3.7');
        my $program = $sync->start_program(
            command => ['/bin/sleep', '120'],
            session => $sync->snapshot->sessions->first
        );
        my $came = LibTmuxFixture->job_readlink($sync, $root,
            'sleep 0.7; command -p readlink "$@"');
        my $loop  = IO::Async::Loop::Ppoll->new;
        my $pause = sub { $loop->loop_once(0.01) };
        my %end   = (
            'a deadline' => sub ($async, $call) { $loop->await($call); },
            'a cancelled Future' => sub ($async, $call) { $call->cancel },
            'a closed facade'    =>
                sub ($async, $call) { $loop->await($async->close) }
        );

        for my $kind (sort keys %end) {
            my $ran = 0;
            for (1 .. 3) {
                my $async = LibTmux::Async::Server->new(
                    loop        => $loop,
                    socket_path => "$root/s",
                    config_file => '/dev/null',
                    executable  => LibTmuxFixture->test_tmux,
                    timeout     => $kind eq 'a deadline' ? 0.5 : 5
                );
                my $call = $async->terminate_program(
                    program => $program,
                    signal  => 'CONT'
                );
                my $started = $came->('starts', $pause);
                $end{$kind}->($async, $call);
                $ran++ if $started && $came->('ends', $pause);
                $loop->await($async->close);
            }
            $loop->await($loop->delay_future(after => 0.2));
            my $left;
            try {
                $left = [
                    sort split /\n/,
                    $sync->cmd('list-sessions', '-F', '#{session_name}')
                        ->stdout
                ];
            }
            catch ($error) { $left = "$error" }
            T2->is(
                [$left,          $ran],
                [['one', 'two'], 3],
                "the sessions stay when $kind ends the client of a job"
            );
        }
    },
    timeout => 5
);
T2->done_testing;
