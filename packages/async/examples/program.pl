use v5.44;
use File::Temp ();
use IO::Async::Loop::Ppoll;
use LibTmux::Async::Server;

my $owned   = !@ARGV;
my $private = File::Temp->newdir('libtmux-perl-XXXXXX', TMPDIR => 1);
my $socket  = shift @ARGV  // "$private/tmux.sock";
my $tmux    = shift(@ARGV) // 'tmux';

my $loop   = IO::Async::Loop::Ppoll->new;
my $server = LibTmux::Async::Server->new(
    loop        => $loop,
    socket_path => $socket,
    executable  => $tmux,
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
    my $run = $server->run_program(
        command => [
            $^X, '-e',
            'print "$ARGV[0]|$ENV{DEMO_TOKEN}\n"; ' . $drawn . ' exit 7',
            'literal $arg;',
        ],
        environment => {DEMO_TOKEN => 'ok'},
        timeout     => 10,
    );
    $loop->await($run);
    my $result = $run->get;
    say 'async exit: ',   $result->{exit_code};
    say 'async output: ', $result->{output} =~ s/\n\z//r;

    # example: end run

    my $started = $server->start_program(
        command => [$^X, '-e', 'print "step\n"; ' . $drawn . ' exit 3'],);
    $loop->await($started);
    $program = $started->get;
    my $waited = $server->wait_program(program => $program, timeout => 10);
    $loop->await($waited);
    my $captured = $server->capture_program(program => $program, lines => 20);
    $loop->await($captured);
    say 'async step: ', $waited->get->{exit_code}, ' ',
        $captured->get->{output} =~ s/\n\z//r;
    my $keep = $server->start_program(command => ['/bin/sleep', '60']);
    $loop->await($keep);
    $sleeper = $keep->get;
    my $removed = $server->close_program(program => $program);
    $loop->await($removed);
    $removed->get;
    try {
        my $polled = $server->poll_program(program => $program);
        $loop->await($polled);
        $polled->get;
    }
    catch ($error) {
        die $error unless $error isa LibTmux::X::NoSuchTarget;
        say 'async closed pane: ', ref $error;
    }
    $program = undef;
    my $stopped = $server->terminate_program(
        program => $sleeper,
        signal  => 'TERM',
    );
    $loop->await($stopped);
    my $ended = $server->wait_program(program => $sleeper, timeout => 10);
    $loop->await($ended);
    $ended->get;
}
catch ($error) {
    if ($error isa LibTmux::X::Unsupported) {
        say 'program-owned refused: ', ref $error;
    }
    else { $failure = $error }
}
for my $handle (grep { defined } ($program, $sleeper)) {
    try {
        my $removed = $server->close_program(program => $handle);
        $loop->await($removed);
        $removed->get;
    }
    catch ($cleanup) {
        warn "program cleanup failed: $cleanup\n";
        $failure //= $cleanup;
    }
}
if ($owned) {
    try {
        my $stopped = $server->kill_server;
        $loop->await($stopped);
        $stopped->get;
    }
    catch ($error) {
        $failure //= $error unless $error isa LibTmux::X::NoServer;
    }
}
my $closed = $server->close;
$loop->await($closed);
try { $closed->get }
catch ($cleanup) {
    warn "executor cleanup failed: $cleanup\n";
    $failure //= $cleanup;
}
die $failure if defined $failure;
say 'async program: ok';
