package LibTmux::Async::Server;
use v5.44;
use LibTmux::Async;
use LibTmux::Server;
use LibTmux::Async::Transport;
use LibTmux::Async::X;
use Future::Utils qw(repeat);
use List::Util    qw(max min);

sub new ($class, %args) {
    my %async;
    for my $key (qw(loop max_concurrent max_queue)) {
        $async{$key} = delete $args{$key} if exists $args{$key};
    }
    my $transport = LibTmux::Async::Transport->new(%async);
    return bless {
        core       => LibTmux::Server->new(%args),
        transport  => $transport,
        loop       => $async{loop},
        operations => {},
        kept       => {},
        next_id    => 0,
        closing    => false
    }, $class;
}

sub _submit ($self, $name, %args) {
    my $future   = $self->{loop}->new_future;
    my $admitted = delete $args{-admitted};
    return $future->fail(
        LibTmux::Async::X::Closed->new(message => 'async server is closing'))
        if $self->{closing};
    my $row = delete $args{-row};
    my $operation;
    try {
        $operation =
            $name eq 'attach_argv'
            ? LibTmux::Operation->value($self->{core}->attach_argv(%args))
            : $self->{core}->_operation($name, \%args, -row => $row);
    }
    catch ($error) { return $future->fail($error) }
    my $id = ++$self->{next_id};
    $self->{operations}{$id} = $future;
    $future->on_ready(sub { delete $self->{operations}{$id} });
    my $cancel = $operation->run(
        sub ($request, $done, $fail) {
            $request->{-admitted} = $admitted;
            my $request_future = $self->{transport}->execute(%$request);
            $request_future->on_done(sub ($result) { $done->($result) });
            $request_future->on_fail(sub ($error) { $fail->($error) });
            return
                sub { $request_future->cancel unless $request_future->is_ready };
        },
        sub ($value) { $future->done($value) unless $future->is_ready },
        sub ($error) { $future->fail($error) unless $future->is_ready }
    );
    $future->on_cancel($cancel);
    return $future;
}

# Run an operation to its end whatever its caller does. close waits for it,
# so what a cancelled program run created is removed before the transport
# stops, and a terminal that interrupts the whole process group does not
# cancel its commands. The queue can refuse only its first command, and not
# that one either when the operation is admitted already: a full queue must
# not leave a pane.
sub _keep ($self, $operation, $admitted = false) {
    my $future = $self->{loop}->new_future;
    my $id     = ++$self->{next_id};
    $self->{kept}{$id} = $future;
    $future->on_ready(sub { delete $self->{kept}{$id} });
    $operation->run(
        sub ($request, $done, $fail) {
            my $sent = $self->{transport}->execute(
                %$request,
                shielded  => true,
                -admitted => $admitted
            );
            $admitted = true;
            $sent->on_done(sub ($result) { $done->($result) });
            $sent->on_fail(sub ($error) { $fail->($error) });
            $sent->on_cancel(
                sub {
                    $fail->(
                        LibTmux::X::Cancelled->new(
                            message => 'request was cancelled'
                        )
                    );
                }
            );
            return sub { };
        },
        sub ($value) { $future->done($value) unless $future->is_ready },
        sub ($error) { $future->fail($error) unless $future->is_ready }
    );
    return $future;
}

sub _finish_close ($self, $observer) {
    if (my @kept = values $self->{kept}->%*) {
        my $left = @kept;
        $_->on_ready(sub { $self->_finish_close($observer) unless --$left })
            for @kept;
        return;
    }
    $self->{transport}->close->on_ready(
        sub ($closed) {
            return if $observer->is_ready;
            if   ($closed->is_done) { $observer->done(undef) }
            else                    { $observer->fail(scalar $closed->failure) }
        }
    );
}

sub close ($self) {
    $self->{closing} = true;

    # Cancelling a composite drops the operations inside it from the hash.
    my @active = values $self->{operations}->%*;
    $_->cancel for @active;
    my $observer = $self->{loop}->new_future;
    $self->_finish_close($observer);
    return $observer;
}
sub cmd      ($self, @argv)  { $self->_submit('cmd',      argv => \@argv) }
sub listings ($self, $kind)  { $self->_submit('listings', kind => $kind) }
sub batch ($self, $requests) { $self->_submit('batch', requests => $requests) }
sub execute         ($self, %args) { $self->_submit('execute',         %args) }
sub new_session     ($self, %args) { $self->_submit('new_session',     %args) }
sub new_window      ($self, %args) { $self->_submit('new_window',      %args) }
sub split_pane      ($self, %args) { $self->_submit('split_pane',      %args) }
sub snapshot        ($self, %args) { $self->_submit('snapshot',        %args) }
sub query_panes     ($self, %args) { $self->_submit('query_panes',     %args) }
sub explain_panes   ($self, %args) { $self->_submit('explain_panes',   %args) }
sub rename_session  ($self, %args) { $self->_submit('rename_session',  %args) }
sub rename_window   ($self, %args) { $self->_submit('rename_window',   %args) }
sub link_window     ($self, %args) { $self->_submit('link_window',     %args) }
sub unlink_window   ($self, %args) { $self->_submit('unlink_window',   %args) }
sub move_window     ($self, %args) { $self->_submit('move_window',     %args) }
sub select_window   ($self, %args) { $self->_submit('select_window',   %args) }
sub select_pane     ($self, %args) { $self->_submit('select_pane',     %args) }
sub select_layout   ($self, %args) { $self->_submit('select_layout',   %args) }
sub resize_pane     ($self, %args) { $self->_submit('resize_pane',     %args) }
sub set_title       ($self, %args) { $self->_submit('set_title',       %args) }
sub send_keys       ($self, %args) { $self->_submit('send_keys',       %args) }
sub send_text       ($self, %args) { $self->_submit('send_text',       %args) }
sub capture_pane    ($self, %args) { $self->_submit('capture_pane',    %args) }
sub kill_pane       ($self, %args) { $self->_submit('kill_pane',       %args) }
sub kill_window     ($self, %args) { $self->_submit('kill_window',     %args) }
sub kill_session    ($self, %args) { $self->_submit('kill_session',    %args) }
sub kill_server     ($self, %args) { $self->_submit('kill_server',     %args) }
sub clients         ($self, %args) { $self->_submit('clients',         %args) }
sub attach_argv     ($self, %args) { $self->_submit('attach_argv',     %args) }
sub detach_client   ($self, %args) { $self->_submit('detach_client',   %args) }
sub set_option      ($self, %args) { $self->_submit('set_option',      %args) }
sub get_option      ($self, %args) { $self->_submit('get_option',      %args) }
sub unset_option    ($self, %args) { $self->_submit('unset_option',    %args) }
sub set_hook        ($self, %args) { $self->_submit('set_hook',        %args) }
sub show_hooks      ($self, %args) { $self->_submit('show_hooks',      %args) }
sub set_environment ($self, %args) { $self->_submit('set_environment', %args) }
sub get_environment ($self, %args) { $self->_submit('get_environment', %args) }

sub unset_environment ($self, %args) {
    $self->_submit('unset_environment', %args);
}
sub set_buffer    ($self, %args) { $self->_submit('set_buffer',    %args) }
sub show_buffer   ($self, %args) { $self->_submit('show_buffer',   %args) }
sub delete_buffer ($self, %args) { $self->_submit('delete_buffer', %args) }

# A cancelled start is not dropped between two tmux commands: it runs on,
# sees that its caller has gone, and removes the pane it created.
sub start_program ($self, %args) {
    my $caller = $self->{loop}->new_future;
    return $caller->fail(
        LibTmux::Async::X::Closed->new(message => 'async server is closing'))
        if $self->{closing};
    my $operation;
    try {
        $operation = $self->{core}->_operation('start_program', \%args,
            -gone => sub { $caller->is_cancelled });
    }
    catch ($error) { return $caller->fail($error) }
    my $id = ++$self->{next_id};
    $self->{operations}{$id} = $caller;
    $caller->on_ready(sub { delete $self->{operations}{$id} });
    my $program;
    $caller->on_cancel(sub { $self->_remove($program) if $program });
    $self->_keep($operation)->on_ready(
        sub ($work) {
            return                if $caller->is_ready;
            $program = $work->get if $work->is_done;

            # Not from inside the start, which would take an exception in a
            # callback of the caller's for its own and remove the pane.
            $self->{loop}->later(
                sub {
                    return if $caller->is_ready;
                    if   ($program) { $caller->done($program) }
                    else            { $caller->fail(scalar $work->failure) }
                }
            );
        }
    );
    return $caller;
}

# Kept, so a facade that is closing still removes the pane.
sub _remove ($self, $program) {
    return $self->_keep(
        $self->{core}->operation('close_program', program => $program), true);
}

sub poll_program ($self, %args) {
    $self->_submit('poll_program', %args);
}

sub capture_program ($self, %args) {
    $self->_submit('capture_program', %args);
}

sub terminate_program ($self, %args) {
    $self->_submit('terminate_program', %args);
}

sub close_program ($self, %args) {
    $self->_submit('close_program', %args);
}

# Composite Futures join the operations close cancels.
sub _composite ($self, $name, $args, $build) {
    try { $self->{core}->_validate_options($name, $args) }
    catch ($error) { return $self->{loop}->new_future->fail($error) }
    my $future = $build->();
    my $id     = ++$self->{next_id};
    $self->{operations}{$id} = $future;
    $future->on_ready(sub { delete $self->{operations}{$id} });
    return $future;
}

sub wait_program ($self, %args) {
    my $admitted = delete $args{-admitted};
    return $self->_composite(
        'wait_program',
        \%args,
        sub {
            my $loop  = $self->{loop};
            my $pause = 0;
            my ($row, $ended, $known);

            # The limit counts after a read, so each wait reads once and no
            # exit that a read has under way is lost.
            my $limited  = exists $args{timeout};
            my $deadline = $limited ? $loop->time + $args{timeout} : undef;
            my $exit     = repeat {
                my $left = $limited ? $deadline - $loop->time : $pause;
                my $rest =
                      $pause
                    ? $loop->delay_future(after => max(0, min($pause, $left)))
                    : $loop->new_future->done;
                $pause = $pause < 0.1 ? ($pause || 0.005) * 2 : 0.2;
                $rest->then(
                    sub {
                        $self->_submit(
                            'poll_program',
                            program   => $args{program},
                            -admitted => $admitted,
                            -row      => \$row
                        );
                    }
                );
            }
            until => sub ($poll) {
                return true if $poll->is_failed;
                $ended = $poll->get // $ended;
                my $now  = $loop->time;
                my $late = $limited && $now >= $deadline;
                return $late unless $ended;
                $known //= $now;
                return $late
                    || LibTmux::Program::_settled($row, $now - $known,
                    $limited);
            };
            return $exit->then(
                sub (@) {
                    return Future->done($ended) if $ended;
                    Future->fail(
                        LibTmux::X::Timeout->new(
                            message =>
                                'program still runs after the wait timeout'
                        )
                    );
                },
                sub (@failure) {
                    $ended ? Future->done($ended) : Future->fail(@failure);
                }
            );
        }
    );
}

sub run_program ($self, %args) {
    return $self->_composite(
        'run_program',
        {%args},
        sub {
            my %wait =
                map { $_ => delete $args{$_} }
                grep { exists $args{$_} } 'timeout';
            my %screen = map { $_ => delete $args{$_} }
                grep { exists $args{$_} } qw(lines max_bytes);
            my $program;

            # The start is the run's one place in the queue.
            my $run = $self->start_program(%args)->then(
                sub ($started) {
                    $program = $started;
                    $self->wait_program(
                        program   => $program,
                        -admitted => true,
                        %wait
                    );
                }
            )->then(
                sub ($exit) {
                    $self->_submit(
                        'capture_program',
                        program   => $program,
                        -admitted => true,
                        %screen
                    )->then(
                        sub ($screen) {
                            Future->done(
                                {%$exit, %$screen, cleanup_error => undef});
                        }
                    );
                }
            )->followed_by(
                sub ($work) {
                    return $work unless $program;

                    # A removal that fails takes nothing from what the run
                    # already knows.
                    $self->_remove($program)->followed_by(
                        sub ($closed) {
                            return $work
                                if $work->is_failed || $closed->is_done;
                            return Future->done(
                                {
                                    $work->get->%*,
                                    cleanup_error => scalar $closed->failure
                                }
                            );
                        }
                    );
                }
            );
            $run->on_cancel(sub { $self->_remove($program) if $program });
            return $run;
        }
    );
}

=head1 NAME

LibTmux::Async::Server - Optional Future facade over the core protocol

=head1 SYNOPSIS

    use v5.44;
    use IO::Async::Loop::Ppoll;
    use LibTmux::Async::Server;
    my $loop = IO::Async::Loop::Ppoll->new;
    my $server = LibTmux::Async::Server->new(loop => $loop, socket_name => 'owned');
    my $capture = $server->snapshot;
    $loop->await($capture);
    my $panes = $capture->get->panes->where({ active => true });
    $loop->await($server->close);

=head1 METHODS

=head2 new

C<new(loop =E<gt> $loop, %connection_options)> constructs without I/O.
Borrow an L<IO::Async::Loop::Ppoll>; connection options belong to
L<LibTmux::Server/new>. C<max_concurrent> and C<max_queue> configure the
owned L<LibTmux::Async::Transport>. Its L<backend and signal contract|LibTmux::Async::Transport/new>
applies to this facade. No event loop is run implicitly.

=head2 close

Cancel active operations, suppress subsequent command continuations, reject
new operations, and return a fresh cleanup observer L<Future>. The removal of
a pane that a cancelled L</start_program> or L</run_program> created is not
cancelled: it finishes first, and its own failure is not reported. Only
successful C<is_done> completion proves owned processes and pipes finished. A
tmux command that is removing a program's pane is not counted: where its Future
is cancelled or its time is up, it is left to finish on its own.
Cancellation of an observer does not cancel cleanup. The caller must drive its
borrowed loop through shutdown. No tmux server is destroyed by closing this
facade, with one exception: on tmux 3.7 to 3.7c, stopping a command can end the
server while a hook of yours runs a job for that command, as
L<LibTmux::Server/start_program> describes. Let the Futures finish first there.

=head1 CORE OPERATIONS

Each operation below returns a L<Future> yielding exactly one value with the
corresponding core method's result and error contract. Void core methods yield
one C<undef>. Failures contain the original typed core exception. Preparation
and result parsing use L<LibTmux::Operation>; no blocking core operation runs
inside the event loop. Captured L<LibTmux::Selection> filtering stays local.
Cancelling a Future requests process cleanup and prevents later requests; it
cannot reverse already accepted mutations. Independent operations may overlap;
C<batch> requests remain ordered. C<Future::AsyncAwait> is optional caller syntax.

=head2 execute

See L<LibTmux::Server/execute> for arguments, returned value, and completion.

=head2 cmd

See L<LibTmux::Server/cmd> for arguments, returned value, and completion.

=head2 new_session

See L<LibTmux::Server/new_session> for arguments, returned value, and completion.

=head2 new_window

See L<LibTmux::Server/new_window> for arguments, returned value, and completion.

=head2 split_pane

See L<LibTmux::Server/split_pane> for arguments, returned value, and completion.

=head2 snapshot

See L<LibTmux::Server/snapshot> for arguments, returned value, and completion.

=head2 listings

See L<LibTmux::Server/listings> for arguments, returned value, and completion.

=head2 query_panes

See L<LibTmux::Server/query_panes> for arguments, returned value, and completion.
Its observer runs inline in void context; a returned L<Future> is ignored.
Cancellation before the decision suppresses it. If the observer cancels its
query or calls L</close>, cancellation takes precedence over subsequent return
or exception delivery. Continue driving the loop until close cleanup completes.

=head2 explain_panes

See L<LibTmux::Server/explain_panes> for arguments, returned value, and completion.

=head2 rename_session

See L<LibTmux::Server/rename_session> for arguments, returned value, and completion.

=head2 rename_window

See L<LibTmux::Server/rename_window> for arguments, returned value, and completion.

=head2 link_window

See L<LibTmux::Server/link_window> for arguments, returned value, and completion.

=head2 unlink_window

See L<LibTmux::Server/unlink_window> for arguments, returned value, and completion.

=head2 move_window

See L<LibTmux::Server/move_window> for arguments, returned value, and completion.

=head2 select_window

See L<LibTmux::Server/select_window> for arguments, returned value, and completion.

=head2 select_pane

See L<LibTmux::Server/select_pane> for arguments, returned value, and completion.

=head2 select_layout

See L<LibTmux::Server/select_layout> for arguments, returned value, and completion.

=head2 resize_pane

See L<LibTmux::Server/resize_pane> for arguments, returned value, and completion.

=head2 set_title

See L<LibTmux::Server/set_title> for arguments, returned value, and completion.

=head2 send_keys

See L<LibTmux::Server/send_keys> for arguments, returned value, and completion.

=head2 send_text

See L<LibTmux::Server/send_text> for arguments, returned value, and completion.

=head2 capture_pane

See L<LibTmux::Server/capture_pane> for arguments, returned value, and completion.

=head2 kill_pane

See L<LibTmux::Server/kill_pane> for arguments, returned value, and completion.

=head2 kill_window

See L<LibTmux::Server/kill_window> for arguments, returned value, and completion.

=head2 kill_session

See L<LibTmux::Server/kill_session> for arguments, returned value, and completion.

=head2 kill_server

See L<LibTmux::Server/kill_server> for arguments, returned value, and completion.

=head2 clients

See L<LibTmux::Server/clients> for arguments, returned value, and completion.

=head2 attach_argv

See L<LibTmux::Server/attach_argv> for arguments, returned value, and completion.

=head2 detach_client

See L<LibTmux::Server/detach_client> for arguments, returned value, and completion.

=head2 set_option

See L<LibTmux::Server/set_option> for arguments, returned value, and completion.

=head2 get_option

See L<LibTmux::Server/get_option> for arguments, returned value, and completion.

=head2 unset_option

See L<LibTmux::Server/unset_option> for arguments, returned value, and completion.

=head2 set_hook

See L<LibTmux::Server/set_hook> for arguments, returned value, and completion.

=head2 show_hooks

See L<LibTmux::Server/show_hooks> for arguments, returned value, and completion.

=head2 set_environment

See L<LibTmux::Server/set_environment> for arguments, returned value, and completion.

=head2 get_environment

See L<LibTmux::Server/get_environment> for arguments, returned value, and completion.

=head2 unset_environment

See L<LibTmux::Server/unset_environment> for arguments, returned value, and completion.

=head2 set_buffer

See L<LibTmux::Server/set_buffer> for arguments, returned value, and completion.

=head2 show_buffer

See L<LibTmux::Server/show_buffer> for arguments, returned value, and completion.

=head2 delete_buffer

See L<LibTmux::Server/delete_buffer> for arguments, returned value, and completion.

=head2 batch

See L<LibTmux::Server/batch> for arguments, returned value, and completion.

=head2 start_program

See L<LibTmux::Server/start_program> for arguments, returned value, and completion.
The start takes one place in the queue: only its first command can fail with
L<QueueFull|LibTmux::Async::X/QueueFull>, before anything is created.
Cancelling the Future while the program is starting does not stop the tmux
command in flight: the start reads its answer and, instead of running the
program, removes the pane it had created. A program that tmux had not been
told to run by then is never run; one it had been told to run loses its pane
as L</close_program> describes. L</close> waits for that removal.
An exception from a callback on the Future reaches the loop, and the program
runs on.

versionadded: 0.004

=head2 poll_program

See L<LibTmux::Server/poll_program> for arguments, returned value, and completion.

versionadded: 0.004

=head2 wait_program

See L<LibTmux::Server/wait_program> for arguments, returned value, and completion.
The wait polls on loop timers, so other Futures on the loop keep running and
other operations can start while it is pending. Cancelling the Future stops
the wait and leaves the program running. C<timeout> does not break off a read
that is under way: the wait ends with that read, which a full queue delays.

versionadded: 0.004

=head2 capture_program

See L<LibTmux::Server/capture_program> for arguments, returned value, and completion.

versionadded: 0.004

=head2 terminate_program

See L<LibTmux::Server/terminate_program> for arguments, returned value, and completion.

versionadded: 0.004

=head2 close_program

See L<LibTmux::Server/close_program> for arguments, returned value, and completion.
Cancelling the Future does not stop a tmux command that is removing the pane by
then.

versionadded: 0.004

=head2 run_program

See L<LibTmux::Server/run_program> for arguments, returned value, and completion.
The run takes one place in the queue, as L</start_program> does: a full queue
refuses it before anything is created, and delays its later commands but never
refuses them. Cancelling the Future after the program started requests removal
of its pane, which a full queue delays too, and does not wait for it;
cancelling earlier is as L</start_program> describes. L</close> cancels a run
the same way and waits for the removal.

To end a run on a signal, watch the signal with the loop
(L<IO::Async::Loop/watch_signal>), cancel the Future there, and drive the loop
until L</close> is done. A C<Ctrl-C> that reaches the whole process group does
not stop the commands that create or remove a pane. A handler in C<%SIG> that
dies can break off the library's own callbacks, and then the pane can stay and
L</close> never finish.

versionadded: 0.004

=cut
