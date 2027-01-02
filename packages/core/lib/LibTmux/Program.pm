package LibTmux::Program;
use v5.44;
use Config ();

sub _new       ($class, %fields) { bless {%fields}, $class }
sub pane_id    ($self)           { $self->{pane_id} }
sub window_id  ($self)           { $self->{window_id} }
sub session_id ($self)           { $self->{session_id} }
sub server_id  ($self)           { $self->{server_id} }
sub generation ($self)           { $self->{generation} }

my @names = split ' ', $Config::Config{sig_name} // '';
my %number;

# The last names are other ones for signals named before.
@number{@names} = split ' ', $Config::Config{sig_num} // '';

# tmux reports a number on Linux and a name where sys_signame exists.
sub _signal ($text) {
    (my $name = uc $text) =~ s/\ASIG//;
    return ($name + 0, $names[$name]) if $name =~ /\A[0-9]+\z/;
    return ($number{$name}, $name);
}

# How long a wait looks on once tmux has the status, until it calls the pane
# dead. It does that when it has read the terminal empty, which a child of the
# program can put off for as long as it lives, and when a pipe-pane has read all
# output. Removing the pane drops what such a pipe has not read, so a wait
# without a limit of its own gives that more time, and one with a limit all.
# https://github.com/tmux/tmux/blob/3.7/window.c#L372-L384
use constant {SETTLE => 0.5, PIPED => 30};

sub _settled ($row, $since, $limited) {
    return true if $row->{pane_dead};
    return $since >= SETTLE unless $row->{pane_pipe};
    return !$limited && $since >= PIPED;
}

sub _exit ($row) {
    my ($status, $signal) = $row->@{qw(pane_dead_status pane_dead_signal)};
    return undef unless length($status) || length($signal);
    return {exit_code => $status + 0, signal => undef, signal_name => undef}
        unless length $signal;
    my ($number, $name) = _signal($signal);
    return {exit_code => undef, signal => $number, signal_name => $name};
}

# The state, parent and start time /proc has for a process, or undef. Its name
# comes first, in parentheses, and can hold any character.
sub _process ($id) {
    open my $in, '<', "/proc/$id/stat" or return undef;
    my $line = do { local $/; <$in> }
        // return undef;
    my @field = split ' ', $line =~ s/.*\)//sr;
    return {state => $field[0], parent => $field[1], started => $field[19]};
}

# Linux gives the ID of a reaped process to another one, so the start time is
# kept with it. It is undef for an ID that names no child of the daemon here:
# the process was reaped, or the daemon is in another PID namespace.
sub _recorded ($id, $daemon) {
    my $process = _process($id);
    return {
        id      => $id,
        started => $process && $process->{parent} eq $daemon
        ? $process->{started}
        : undef
    };
}

sub _running ($recorded) {
    my $process = _process($recorded->{id}) // return false;
    return $process->{started} eq $recorded->{started}
        && $process->{state} !~ /[XxZ]/;
}

# Whether the daemon has reaped the process, where /proc can tell.
sub _reaped ($recorded) {
    return false unless defined $recorded->{started};
    my $process = _process($recorded->{id}) // return true;
    return $process->{started} ne $recorded->{started};
}

# What a start records of its pane, to tell later whether rows are gone.
our @BEGAN = qw(history_limit history_generation pane_width pane_height);

# Whether tmux can have deleted rows of the history. A pane that keeps none can
# have lost any, and somebody can have raised the limit since. From 3.8 tmux
# counts the rows that scrolled in and the ones a full history dropped, and how
# often the history was cleared or wrapped to another width.
# https://github.com/tmux/tmux/blob/3.8/grid.c#L449-L526
# https://github.com/tmux/tmux/blob/3.8/grid.c#L1609
sub _dropped ($row, $began) {
    my ($full) =
        sort { $a <=> $b } map { $_->{history_limit} } $row, $began;
    return true if !$full;
    return $row->{history_collected} > 0
        || $row->{history_added} > 0
        && $row->{history_generation} ne $began->{history_generation}
        if length $row->{history_collected};

    # 3.7 counts nothing. A scroll that finds the history full drops a tenth of
    # it, and at least one row, and then adds one, so a history filled to more
    # than the rest can have lost rows. A taller pane takes rows back from it,
    # and a wider one joins as many as fit: this is the most it can have held
    # at the size the pane had first.
    # https://github.com/tmux/tmux/blob/3.7/grid.c#L384-L445
    my ($wide, $high) = $began->@{qw(pane_width pane_height)};
    my $joined = int(($row->{pane_width} + $wide - 1) / $wide);
    my $held   = ($row->{history_size} + $row->{pane_height}) * $joined - $high;
    return $held > $full - (int($full / 10) || 1);
}

# Whether tmux can have output of an ended program that it has not read. It
# calls the pane dead once the terminal holds none.
# https://github.com/tmux/tmux/blob/3.7/window.c#L372-L384
sub _unread ($row) { !$row->{pane_dead} && defined _exit($row) }

# Keep the last rows and bytes of a capture that reaches as many rows above the
# screen as it may keep, starting at a row or at least a character. Nothing
# shows the rows that the alternate screen covers.
sub _screen ($bytes, $row, $lines, $max_bytes, $began) {
    $bytes =~ s/\n+\z/\n/;
    $bytes = '' if $bytes eq "\n";
    my @rows  = split /^/, $bytes;
    my $above = $row->{history_size} > $lines;
    my $truncated =
           $above
        || $row->{alternate_on}
        || _unread($row)
        || _dropped($row, $began);

    # Joined rows are fewer, and the first can be the end of a longer one.
    shift @rows if $above && @rows > 1 && @rows <= $lines;
    if (@rows > $lines) {
        @rows      = @rows[-$lines .. -1];
        $truncated = true;
    }
    my $output = join '', @rows;
    my $cut    = length($output) - $max_bytes;
    if ($cut > 0) {
        my $at_row = substr($output, $cut - 1, 1) eq "\n";
        $output    = substr $output, $cut;
        $truncated = true;
        $output =~ s/\A[^\n]*\n(?=.)//s || $output =~ s/\A[\x80-\xBF]+//
            unless $at_row;
    }
    return {output => $output, truncated => !!$truncated};
}

=head1 NAME

LibTmux::Program - One terminal program in a pane the library created

=head1 SYNOPSIS

    use v5.44;
    use LibTmux::Server;
    my $server  = LibTmux::Server->new(socket_name => 'application');
    my $program = $server->start_program(command => ['make', 'test']);
    my $exit    = $server->wait_program(program => $program, timeout => 600);
    say $server->capture_program(program => $program)->{output};
    $server->close_program(program => $program);

=head1 DESCRIPTION

L<LibTmux::Server/start_program> returns this handle, on tmux 3.7 or newer. It
names the pane that holds the program, and the window, session and daemon
generation the pane belongs to. It also keeps the ID and start time of the
process tmux started, how tmux tells whether the pane still holds it, and the
size the pane had.
The handle is plain captured data: reading it performs no I/O, what it names
never changes, and dropping it leaves the pane in place. It remembers when a
method has found that somebody else respawned the pane, and every later call says
so too. Pass it back to
L<LibTmux::Server/wait_program>, L<LibTmux::Server/capture_program>,
L<LibTmux::Server/terminate_program> and L<LibTmux::Server/close_program>, or to
the same methods on L<LibTmux::Async::Server>.

versionadded: 0.004

=head1 METHODS

=head2 pane_id

Return the ID of the pane the program runs in, such as C<%4>. Give it to
L<LibTmux::Server/send_text> or L<LibTmux::Server/send_keys> to type into the
program.

=head2 window_id

Return the ID of the window that holds the pane.

=head2 session_id

Return the ID of the session the window was created in.

=head2 server_id

Return the socket path of the daemon that owns the pane.

=head2 generation

Return the daemon generation the pane belongs to. A program method throws
L<LibTmux::X/StaleReference> when the socket now reaches another generation.

=cut
