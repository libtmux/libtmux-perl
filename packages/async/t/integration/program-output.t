use v5.44;
use Test2::V1;
use IO::Async::Loop::Ppoll;
use LibTmux::Async::Server;
use LibTmuxFixture;

# An async wait reports the exit as soon as tmux has it, also while a child of
# the program keeps the terminal open. Below tmux 3.7 no program runs, which
# program.t shows.
LibTmuxFixture->run(
    sub ($sync, $root) {
        $sync->new_session(
            name    => 'keep',
            command => ['/bin/sleep', '600']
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

        # A child of the program holds its terminal when it has ended.
        my $left = $async->run_program(
            command => [
                '/bin/sh', '-c',
                '(trap "" HUP; exec timeout 3 yes) & sleep 0.1; exit 7'
            ],
            timeout => 2
        );
        $loop->await($left);
        T2->is($left->is_done && $left->get->{exit_code},
            7, 'an async run reports the exit of a program that left a child')
            or T2->diag($left->failure);

        # tmux has the exit, and its answers say the terminal is still open.
        # Return the exit, whether the wait read again, and whether it ended
        # long before a timeout of 20 seconds.
        my $known = sub ($hook, %args) {
            my $program =
                $sync->start_program(command => ['/bin/sh', '-c', 'exit 7']);
            $sync->wait_program(program => $program, timeout => 10);
            my $submit = \&LibTmux::Async::Server::_submit;
            my $reads  = 0;
            my $from   = time;
            no warnings 'redefine';
            local *LibTmux::Async::Server::_submit = sub ($self, $name, %to) {
                $hook->($program, ++$reads);
                my $read = $self->$submit($name, %to);
                $read->on_done(
                    sub ($exit) {
                        $to{-row}->$* = {pane_dead => 0, pane_pipe => 0};
                    }
                );
                return $read;
            };
            my $wait = $async->wait_program(program => $program, %args);
            $loop->await($wait);
            my $early = time - $from < 10;
            $sync->close_program(program => $program);
            return [
                $wait->is_done ? $wait->get->{exit_code} : $wait->failure,
                $reads > 1, $early
            ];
        };
        my $nothing = sub ($program, $reads) { };
        T2->is(
            $known->($nothing, timeout => 20),
            [7, true, true],
            'an async wait gives the output time and then reports the exit'
        );
        T2->is($known->($nothing, timeout => 0.45)->[0],
            7, 'an async wait whose time is over reports the exit it knows');
        my $ended =
            $sync->start_program(command => ['/bin/sh', '-c', 'exit 7']);
        $sync->wait_program(program => $ended, timeout => 10);
        my $short = $async->wait_program(program => $ended, timeout => 0.0001);
        $loop->await($short);
        T2->is($short->is_done ? $short->get->{exit_code} : $short->failure,
            7, 'an async wait reads once however short its limit is');
        $sync->close_program(program => $ended);
        my $kill = sub ($program, $reads) {
            $sync->kill_pane(pane => $program->pane_id) if $reads == 2;
        };
        T2->is(
            $known->($kill, timeout => 20),
            [7, true, true],
            'and so does one whose pane is gone at the next read'
        );

        # A child that writes without a pause: tmux has the exit and does not
        # call the pane dead.
        my $flood = sub ($child, $limit) {
            my $run = $async->run_program(
                command => [
                    '/bin/sh', '-c',
                    "timeout -s KILL $child yes bg & sleep 0.3; exit 7"
                ],
                timeout => $limit
            );
            $loop->await($run);
            return $run->is_done ? $run->get : {};
        };
        my (@exits, $truncated);
        for (1 .. 6) {
            my $run = $flood->(8, 5);
            push @exits, $run->{exit_code};
            $truncated ||= $run->{truncated};
        }
        T2->is(
            \@exits,
            [(7) x 6],
            'a child that writes without a pause does not hide the exit'
        );
        T2->ok($truncated, 'and the output is said to miss rows');

        # The limit is far off, so that a busy machine does not come near it.
        my $from = time;
        my $run  = $flood->(60, 50);
        T2->is([$run->{exit_code}, time - $from < 30],
            [7, true], 'and a wait does not need its limit');
        $loop->await($async->close);
    },
    timeout => 5
);
T2->done_testing;
