use v5.44;
use FindBin;
use POSIX qw(_exit);
use lib "$FindBin::Bin/../local/lib/perl5", "$FindBin::Bin/lib";
use LibTmuxDev qw(perl_files tidy_text);
die "Usage: perl scripts/format.pl --check|--write\n"
    unless @ARGV == 1 && $ARGV[0] =~ /\A--(?:check|write)\z/;
my $mode = $ARGV[0];
chdir "$FindBin::Bin/.." or die $!;
my @files   = perl_files();
my $workers = $ENV{LIBTMUX_JOBS} // 4;
die "LIBTMUX_JOBS must be a positive integer\n"
    unless $workers =~ /\A[1-9][0-9]*\z/;
$workers = @files if $workers > @files;

sub process_files ($list) {
    my @differs;
    for my $file (@$list) {
        open my $in, '<:raw', $file or die "$file: $!";
        my $source    = do { local $/; <$in> };
        my $formatted = tidy_text($source);
        next if $source eq $formatted;
        if ($mode eq '--check') {
            push @differs, $file;
        }
        else {
            open my $out, '>:raw', $file or die "$file: $!";
            print {$out} $formatted;
            close $out or die "$file: $!";
        }
    }
    return @differs;
}

my @failed_files;
if ($workers <= 1) {
    @failed_files = process_files(\@files);
}
else {
    my @buckets = map { [] } 0 .. ($workers - 1);
    push $buckets[$_ % $workers]->@*, $files[$_] for 0 .. $#files;
    my @children;
    for my $bucket (@buckets) {
        pipe(my $read, my $write) or die "pipe: $!";
        my $pid = fork() // die "fork: $!";
        if (!$pid) {
            close $read;
            my $ok = eval {
                my @bad = process_files($bucket);
                print {$write} "$_\n" for @bad;
                close $write or die "close pipe: $!";
                1;
            };
            warn $@ unless $ok;
            _exit($ok ? 0 : 1);
        }
        close $write;
        push @children, [$pid, $read];
    }
    my $worker_error = 0;
    for my $child (@children) {
        my ($pid, $read) = @$child;
        while (my $line = <$read>) {
            chomp $line;
            push @failed_files, $line;
        }
        close $read;
        waitpid($pid, 0);
        $worker_error = 1 if $?;
    }
    exit 1 if $worker_error;
}

if (@failed_files) {
    warn "Formatting differs: $_\n" for sort @failed_files;
    exit 1;
}
exit 0;
