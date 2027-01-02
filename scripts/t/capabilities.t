use v5.44;
use FindBin;
use Test2::V1;
use LibTmux::Schema;
use LibTmux::Server;
use LibTmux::Async::Server;
use LibTmuxDev qw(capability_manifest);

# The refusals read the catalog, and the manifest at the repository root is
# generated from it; a hand edit to either side alone fails here.
my $catalog = LibTmux::Schema->catalog;
open my $in, '<:raw', "$FindBin::Bin/../../capabilities.json"
    or die "Read capabilities.json: $!";
my $committed = do { local $/; <$in> };
T2->ok($committed eq capability_manifest($catalog),
    'capabilities.json is the manifest the capability registry generates');
my %seen;

for my $key (sort keys $catalog->{capabilities}->%*) {
    my $entry = $catalog->{capabilities}{$key};
    my $id    = $entry->{id};
    T2->ok($id =~ /\A[a-z][a-z0-9]*(?:-[a-z0-9]+)*\z/ && !$seen{$id}++,
        "$key has one kebab-case ID");
    T2->ok(LibTmux::Server->at_least($entry->{since}, $catalog->{minimum_tmux}),
        "$id starts at or above the supported floor");
    T2->ok($entry->{error}->isa('LibTmux::X'),
        "$id refuses with a typed error");
    my @missing = grep {
        my ($class, $method) = /\A(.+)::([a-z_0-9]+)\z/;
        !($class && $class->can($method))
    } $entry->{apis}->@*;
    T2->is(\@missing, [], "$id names only methods that exist");
}
T2->done_testing;
