use v5.44;
use Test2::V1;
use LibTmuxFixture;

# tmux also leaves the terminal of an ended program open while a user's
# pipe-pane has output to read, and drops that output with the pane. The reader
# here starts five seconds after the program's last row, and the output is more
# than a pipe of the kernel holds.
my $rows = LibTmuxFixture->PIPED_ROWS;

LibTmuxFixture->run(
    sub ($server, $root) {
        my $keep = $server->new_session(
            name    => 'keep',
            command => ['/bin/sleep', '120']
        );
        my $version =
            $server->cmd('display-message', '-p', '#{version}')->stdout =~
            s/\n\z//r;
        return T2->pass("no program runs on tmux $version")
            unless $server->at_least($version, '3.7');
        my $log = "$root/run";
        $server->cmd('set-hook', '-g', 'after-new-session',
            q(pipe-pane ") . LibTmuxFixture->late_reader($log) . q("));
        my $run;
        my $limits = LibTmuxFixture->limited(
            sub {
                $run = $server->run_program(
                    command => LibTmuxFixture->piped_program($log),
                    timeout => 20
                );
            }
        );
        $server->cmd('set-hook', '-gu', 'after-new-session');
        T2->is(
            [$run->{exit_code}, LibTmuxFixture->logged($log), $limits],
            [7,                 $rows,                        'limited'],
            'a run lets the pipe of a hook write its whole log'
        );

        $log = "$root/wait";
        my $program = $server->start_program(
            command => LibTmuxFixture->piped_program($log));
        $server->cmd('pipe-pane', '-t', $program->pane_id,
            LibTmuxFixture->late_reader($log));
        my $exit;
        $limits = LibTmuxFixture->limited(
            sub { $exit = $server->wait_program(program => $program) });
        $server->close_program(program => $program);
        T2->is(
            [$exit->{exit_code}, LibTmuxFixture->logged($log), $limits],
            [7,                  $rows,                        'unlimited'],
            'so does a wait without a limit before the removal'
        );

        # Nothing reads this pipe before the limit.
        my $stuck = $server->start_program(
            command => LibTmuxFixture->piped_program("$root/none"));
        $server->cmd('pipe-pane', '-t', $stuck->pane_id, 'exec sleep 20');
        my $from = time;
        my $told;
        try {
            $told = $server->wait_program(program => $stuck, timeout => 2)
                ->{exit_code};
        }
        catch ($error) { $told = "$error" }
        T2->is([$told, time - $from < 15],
            [7, true], 'and one with a limit reports the exit it knows then');
        $server->close_program(program => $stuck);
    },
    timeout => 5
);
T2->done_testing;
