use v5.44;
use File::Temp ();
use POSIX      ();
use LibTmux::Server;

# Without a socket argument, a private temporary directory holds the server.
my $owned   = !@ARGV;
my $private = File::Temp->newdir('libtmux-perl-XXXXXX', TMPDIR => 1);
my $socket  = shift @ARGV // "$private/tmux.sock";
my $server  = LibTmux::Server->new(
    socket_path => $socket,
    executable  => shift(@ARGV) // 'tmux',
    config_file => '/dev/null',
);

my ($program, $sleeper, $failure);
try {
    # example: begin run
    # Wait for tmux's cursor-position reply (\e[6n) so output draws before exit.
    my $drawn = join ' ',
        'use POSIX (); STDOUT->flush;',
        'my $t = POSIX::Termios->new; $t->getattr(0);',
        '$t->setlflag($t->getlflag & ~(POSIX::ECHO | POSIX::ICANON));',
        '$t->setcc(POSIX::VMIN, 1); $t->setcc(POSIX::VTIME, 0);',
        '$t->setattr(0, POSIX::TCSANOW); syswrite STDOUT, "\e[6n";',
        'my $b = ""; 1 while sysread(STDIN, $b, 1) && $b ne "R";';
    my $result = $server->run_program(
        command => [
            $^X, '-e',
            'print "$ARGV[0]|$ENV{DEMO_TOKEN}\n"; ' . $drawn . ' exit 7',
            'literal $arg;',
        ],
        environment => {DEMO_TOKEN => 'ok'},
        timeout     => 10,
    );
    say 'run exit: ',   $result->{exit_code};
    say 'run output: ', $result->{output} =~ s/\n\z//r;
    say 'truncated: ',  $result->{truncated} ? 'true' : 'false';

    # example: end run

    # example: begin lifecycle
    $program = $server->start_program(
        command => [$^X, '-e', 'print "step\n"; ' . $drawn . ' exit 3'],);
    my $exit   = $server->wait_program(program => $program, timeout => 10);
    my $screen = $server->capture_program(program => $program, lines => 20);
    say 'step exit: ',   $exit->{exit_code};
    say 'step output: ', $screen->{output} =~ s/\n\z//r;
    $sleeper = $server->start_program(command => ['/bin/sleep', '60']);
    $server->close_program(program => $program);
    try { $server->poll_program(program => $program) }
    catch ($error) {
        die $error unless $error isa LibTmux::X::NoSuchTarget;
        say 'closed pane: ', ref $error;
    }
    $program = undef;

    # example: end lifecycle

    $server->terminate_program(program => $sleeper, signal => 'TERM');
    my $stopped = $server->wait_program(program => $sleeper, timeout => 10);
    say 'stopped signal: ', $stopped->{signal_name};
}
catch ($error) {
    if ($error isa LibTmux::X::Unsupported) {
        say 'program-owned refused: ', ref $error;
    }
    else { $failure = $error }
}
for my $handle (grep { defined } ($program, $sleeper)) {
    try { $server->close_program(program => $handle) }
    catch ($cleanup) {
        warn "program cleanup failed: $cleanup\n";
        $failure //= $cleanup;
    }
}
if ($owned) {
    try { $server->kill_server }
    catch ($error) {
        $failure //= $error unless $error isa LibTmux::X::NoServer;
    }
}
die $failure if defined $failure;
