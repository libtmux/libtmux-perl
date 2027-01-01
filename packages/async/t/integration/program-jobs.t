use v5.44;
use Test2::V1;
use IO::Async::Loop::Ppoll;
use LibTmux::Async::Server;
use LibTmuxFixture;

# A hook of the user's runs a job when the library removes a pane. The Future of
# close_program does not wait for its end.
sub slow_removals ($sync, $root, $loop) {
    my $start = \&LibTmux::ProcessJob::start;
    my $limit = 60;
    no warnings 'redefine';
    local *LibTmux::ProcessJob::start = sub ($class, %args) {
        $args{timeout} = $limit
            if grep { $_ eq 'kill-pane' } $args{argv}->@*;
        return $class->$start(%args);
    };
    my $came = sub ($what) {
        for (1 .. 1000) {
            return !!unlink "$root/$what" if -e "$root/$what";
            $loop->loop_once(0.01);
        }
        return false;
    };
    my $panes = sub {
        try { return $sync->cmd('list-panes', '-a')->stdout }
        catch ($error) { return "$error" }
    };
    my $before = $panes->();
    $sync->cmd('set-hook', '-g', 'after-kill-pane',
              "run-shell ': > $root/starts; sleep 4; echo saved;"
            . " : > $root/ends'");
    for my $kind ('a deadline', 'a cancelled Future', 'a closed facade') {
        $limit = $kind eq 'a deadline' ? 2 : 60;
        my $async = LibTmux::Async::Server->new(
            loop        => $loop,
            socket_path => "$root/s",
            config_file => '/dev/null',
            executable  => LibTmuxFixture->test_tmux,
            timeout     => 5
        );
        my $program =
            $loop->await(
            $async->start_program(command => ['/bin/sleep', '120']))->get;
        my $call = $async->close_program(program => $program);
        my @came = $came->('starts');
        $call->cancel       if $kind eq 'a cancelled Future';
        $loop->await($call) if $kind eq 'a deadline';
        my $closed = $loop->await($async->close);
        push @came, !-e "$root/ends", $came->('ends');
        $loop->await($loop->delay_future(after => 0.3));
        T2->is(
            [$call->state, @came, $closed->state, $panes->()],
            [
                $kind eq 'a deadline' ? 'done' : 'cancelled',
                true, true, true, 'done', $before
            ],
            "the sessions stay when $kind comes before the end of a removal"
        );
    }
    $sync->cmd('set-hook', '-gu', 'after-kill-pane');
}

# tmux does not answer the command that removes the pane of a run.
sub failed_removal ($sync, $root, $loop) {
    my $async = LibTmux::Async::Server->new(
        loop        => $loop,
        socket_path => "$root/s",
        config_file => '/dev/null',
        executable  => LibTmuxFixture->test_tmux,
        timeout     => 5
    );
    my $execute = \&LibTmux::Async::Transport::execute;
    no warnings 'redefine';
    local *LibTmux::Async::Transport::execute = sub ($self, %request) {
        return $loop->new_future->fail(
            LibTmux::X::Timeout->new(
                message    => 'no answer in time',
                dispatched => true
            )
        ) if grep { $_ eq 'kill-pane' } $request{argv}->@*;
        return $self->$execute(%request);
    };
    my $run = $loop->await(
        $async->run_program(command => ['/bin/sh', '-c', 'exit 7']));
    my ($told) =
        $run->is_done
        ? [$run->get->{exit_code}, ref $run->get->{cleanup_error}]
        : $run->failure;
    T2->is(
        $told,
        [7, 'LibTmux::X::Timeout'],
        'a run whose pane stays returns its exit and says why'
    );
    $loop->await($async->close);
}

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
        slow_removals($sync, $root, $loop);
        failed_removal($sync, $root, $loop);
    },
    timeout => 5
);
T2->done_testing;
