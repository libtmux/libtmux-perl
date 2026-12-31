use v5.44;
use Test2::V1;
use Scalar::Util qw(blessed);
use LibTmux::Server;
use LibTmux::Program;
use LibTmux::Schema;

delete @ENV{qw(TMUX TMUX_PANE LIBTMUX_SOCKET LIBTMUX_SOCKET_PATH)};

my $server = LibTmux::Server->new(
    executable  => '/missing-libtmux-test',
    socket_name => 'fake'
);

# A fake tmux: the executable reports one release and the daemon another, or
# no daemon answers. Every tmux command it is asked to run is recorded.
sub start ($binary, $daemon, %args) {
    my (@sent, $value, $error);
    my $fake = LibTmux::Server->new(
        executable  => '/missing-libtmux-test',
        socket_name => 'fake'
    );
    $fake->operation('start_program', command => ['true'], %args)->run(
        sub ($request, $done, $fail) {
            my @argv    = $request->{argv}->@*;
            my $command = $argv[-1] eq '-V' ? '-V' : $argv[4];
            push @sent, $command;
            my $absent = $command eq 'display-message' && !defined $daemon;
            my $stdout =
                  $command eq '-V' ? "tmux $binary\n"
                : $command eq 'display-message'
                ? "/owned\t123\t456\t@{[$daemon // '']}\n"
                : $command =~ /\Anew-/ ? "/owned\t123\t456\t\$0\t\@0\t%0\n"
                :                        '';
            $done->(
                bless {
                    stdout    => $absent ? '' : $stdout,
                    stderr    => $absent ? "no server running on /owned\n" : '',
                    exit_code => $absent ? 1                               : 0,
                    signal     => 0,
                    raw_status => $absent ? 256 : 0
                },
                'LibTmux::CommandResult'
            );
            return sub { };
        },
        sub ($result) { $value = $result },
        sub ($caught) { $error = $caught }
    );
    return {sent => \@sent, value => $value, error => $error};
}

sub refused ($attempt, $sent, $label) {
    T2->ok(
        blessed($attempt->{error})
            && $attempt->{error}->isa('LibTmux::X::Unsupported'),
        "$label: LibTmux::X::Unsupported"
    ) or T2->diag($attempt->{error} // 'no error');
    T2->is($attempt->{sent}, $sent,
        "$label: nothing is created (@{$attempt->{sent}})");
}

sub failure ($code, $type, $label) {
    my $caught;
    try { $code->() } catch ($e) {
        $caught = $e
    }
    T2->ok(blessed($caught) && $caught->isa("LibTmux::X::$type"), $label);
}

my $supported = start('3.8', '3.3a');
T2->ok(
    $supported->{value} isa LibTmux::Program,
    'a daemon at the floor starts the program'
);
T2->is(
    $supported->{sent},
    [
        '-V',         'display-message', 'new-session', 'set-option',
        'set-option', 'respawn-pane'
    ],
    'retention is set on the placeholder before the program replaces it'
);
T2->is(start('3.8', undef)->{sent}[2],
    'new-session', 'with no daemon the checked executable starts one');

refused(
    start('3.8', '3.2a'),
    ['-V', 'display-message'],
    'daemon 3.2a under executable 3.8'
);
refused(
    start('3.8', '3.2a', session => '$1'),
    ['-V', 'display-message'],
    'daemon 3.2a with a session target'
);
refused(start('3.2a', '3.8'), ['-V'], 'executable 3.2a');
{
    my $entry = LibTmux::Schema->catalog->{capabilities}{program_owned};
    local $entry->{since} = '3.9';
    my $attempt = start('3.8', '3.8');
    refused(
        $attempt,
        ['-V', 'display-message'],
        'registry since 3.9 against daemon 3.8'
    );
    T2->like(
        $attempt->{error}->message,
        qr/\Aprogram-owned needs tmux 3\.9 or newer; found 3\.8\z/,
        'the refusal names the capability ID and release from the registry'
    );
    refused(
        start('3.8', undef),
        ['-V', 'display-message'],
        'registry since 3.9 with no daemon and executable 3.8'
    );
}

failure(sub { $server->start_program(command => []) },
    'InvalidArgument', 'an empty argv is refused before I/O');
failure(sub { $server->start_program(command => ['a'], shell_command => 'a') },
    'InvalidArgument', 'a shell command string is not accepted');
failure(
    sub {
        $server->start_program(command => ['a'], session => '$1', width => 9);
    },
    'InvalidArgument',
    'geometry with an existing session is refused before I/O'
);
failure(sub { $server->run_program(command => ['a'], lines => 0) },
    'InvalidArgument', 'run_program checks its bounds before it starts');
failure(sub { $server->wait_program(program => '%1') },
    'InvalidArgument', 'a pane ID is not a program handle');
my $handle = LibTmux::Program->_new(
    server_id  => '/owned',
    generation => '123/456',
    pane_id    => '%0'
);
failure(
    sub { $server->terminate_program(program => $handle, signal => 'NOPE') },
    'InvalidArgument', 'an unknown signal name is refused before I/O');

# The pane's PID is this process, so a delivered signal is counted here.
sub terminate ($pane_dead, $status) {
    my $delivered = 0;
    local $SIG{CONT} = sub { $delivered++ };
    my $sent;
    $server->operation(
        'terminate_program',
        program => $handle,
        signal  => 'CONT'
    )->run(
        sub ($request, $done, $fail) {
            my $version = $request->{argv}[-1] eq '-V';
            my $row     = "/owned\t123\t456\t%0\t$pane_dead\t$status\t\t$$\n";
            $done->(
                bless {
                    stdout     => $version ? "tmux 3.8\n" : $row,
                    stderr     => '',
                    exit_code  => 0,
                    signal     => 0,
                    raw_status => 0
                },
                'LibTmux::CommandResult'
            );
            return sub { };
        },
        sub ($result) { $sent = $result },
        sub ($caught) { die $caught }
    );
    return [$sent ? 1 : 0, $delivered];
}
T2->is(terminate('0', ''),
    [1, 1], 'terminate signals the PID of a running pane');
T2->is(terminate('1', '0'),
    [0, 0], 'terminate leaves the PID of a program that ended alone');

my %dead = (pane_dead => '1', pane_dead_status => '', pane_dead_signal => '');
T2->is(LibTmux::Program::_exit({%dead}),
    undef, 'a closed terminal with no wait status is not an exit');
T2->is(
    LibTmux::Program::_exit({%dead, pane_dead_status => '7'}),
    {exit_code => 7, signal => undef, signal_name => undef},
    'an exit status is reported as the exit code'
);
T2->is(
    [
        map {
            LibTmux::Program::_exit({%dead, pane_dead_signal => $_})
                ->@{qw(exit_code signal signal_name)}
        } qw(15 TERM term)
    ],
    [(undef, 15, 'TERM') x 3],
    'a signal number and a signal name in either case are the same signal'
);

T2->is(
    LibTmux::Program::_screen("a\nb\nc\n\n\n", 2, 100),
    {output => "b\nc\n", truncated => true},
    'the last rows are kept and blank rows after them are dropped'
);
T2->is(
    LibTmux::Program::_screen("a\nb\n", 2, 100),
    {output => "a\nb\n", truncated => false},
    'output inside both bounds is whole'
);
T2->is(
    LibTmux::Program::_screen("ab\ncd\nef\n", 9, 5),
    {output => "ef\n", truncated => true},
    'the byte bound starts at a row'
);
T2->is(
    LibTmux::Program::_screen("x\xc3\xa9\xc3\xa9\n", 9, 4),
    {output => "\xc3\xa9\n", truncated => true},
    'a row longer than the byte bound starts at a character'
);
T2->done_testing;
