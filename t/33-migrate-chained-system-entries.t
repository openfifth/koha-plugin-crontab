use Modern::Perl;
use Test::More;
use File::Temp qw(tempdir);

# A system entry that runs several commands with && can be migrated into a
# chained job, but only when EVERY command is a script the policy permits.
# The line is split on whitespace-delimited "&&" and each piece must then
# pass the strict single-command check, so a split that falls inside quotes,
# or any other shell syntax, leaves the entry unmigratable.

my $plugin_dir = $ENV{KOHA_PLUGIN_DIR} || '.';
unshift @INC, $plugin_dir;
unshift @INC, "$plugin_dir/Koha/Plugin/Com/OpenFifth/Crontab/lib";

require Config::Crontab;
use_ok('Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job');
use_ok('Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script');

{
    no warnings 'redefine';
    *Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script::_server_policy_text = sub { return };
}

package FakePlugin;
sub new           { my ( $class, $policy ) = @_; return bless { policy => $policy }, $class; }
sub retrieve_data { $_[0]{policy} }
package FakeCrontab;
sub new  { my ( $class, $ct, $plugin ) = @_; return bless { ct => $ct, plugin => $plugin }, $class; }
sub read { $_[0]{ct} }
package main;

my $dir = tempdir( CLEANUP => 1 );
for my $name (qw(a.pl b.pl c.pl other.pl)) {
    open my $fh, '>', "$dir/$name" or die $!;
    print {$fh} "#!/usr/bin/perl\nuse Getopt::Long;\nGetOptions( 'x=s' => \\\$x, 'confirm' => \\\$c );\n";
    close $fh;
}

my $ct = Config::Crontab->new();
my $b  = Config::Crontab::Block->new();
$b->lines( [ Config::Crontab::Env->new( -name => 'KOHA_CRON_PATH', -value => $dir ) ] );
$ct->last($b);

my $fake   = FakeCrontab->new( $ct, FakePlugin->new("scripts:\n  - path: a.pl\n  - path: b.pl\n  - path: c.pl\n") );
my $script = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script->new( { crontab => $fake } );
my $job    = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new( { crontab => $fake } );

my $P = '$KOHA_CRON_PATH';

# --- splitting ---------------------------------------------------------------------
is_deeply( $job->split_chain('a.pl'),                    ['a.pl'],               'no && : one piece' );
is_deeply( $job->split_chain('a.pl --x 1 && b.pl'),      [ 'a.pl --x 1', 'b.pl' ], 'two pieces' );
is_deeply( $job->split_chain("a.pl  &&\t b.pl   &&  c.pl"), [ 'a.pl', 'b.pl', 'c.pl' ], 'any whitespace around &&, trimmed' );
is_deeply( $job->split_chain('a.pl&&b.pl'),              ['a.pl&&b.pl'],          '&& without whitespace is not a separator' );
is_deeply( $job->split_chain('a.pl &&b.pl'),             ['a.pl &&b.pl'],         '...on either side' );
for my $bad ( 'a.pl && && b.pl', 'a.pl &&', '&& a.pl', ' && ', join( ' && ', ('a.pl') x 11 ) ) {
    is( $job->split_chain($bad), undef, "split refused: $bad" );
}
ok( $job->split_chain( join( ' && ', ('a.pl') x 10 ) ), 'ten pieces is the limit' );

# --- which system entries are migratable ----------------------------------------------------
my @ok = (
    "$P/a.pl && $P/b.pl",
    "$dir/a.pl --x 1 && $dir/b.pl --confirm",
    "$P/a.pl   &&   $P/b.pl",
    "$P/a.pl\t&&\t$P/b.pl",
    "$P/a.pl && $P/b.pl && $P/c.pl",
    "$P/a.pl --x \$(date +%F) && $P/b.pl --x \"v < '\$(date -d '-7 days' +%F)'\"",
    "$P/a.pl >/dev/null 2>&1 && $P/b.pl >> /tmp/log 2>&1",
    "$P/a.pl --x \"p && q\"",                      # a quoted && is just an argument: one command
);
for my $cmd (@ok) {
    my ( $steps, $err ) = $script->chain_steps($cmd);
    ok( $steps && !$err, "migratable: $cmd" ) or diag $err;
    ok( $script->permits($cmd), '  ...and the UI offers it' );
}

my @no = (
    "$P/a.pl && $P/other.pl",                      # a step the policy does not permit
    "$P/other.pl && $P/a.pl",
    "$P/a.pl && $P/b.pl && $P/other.pl",
    "$P/a.pl && /bin/sh -c id",
    "$P/a.pl && touch /tmp/x",
    "$P/a.pl && /usr/bin/b",
    "$P/a.pl && $P/b.pl ; id",
    "$P/a.pl ; id && $P/b.pl",
    "$P/a.pl && $P/b.pl || id",
    "$P/a.pl || $P/b.pl",
    "$P/a.pl && $P/b.pl | sh",
    "$P/a.pl && $P/b.pl &",
    "$P/a.pl & $P/b.pl",
    "$P/a.pl && \$(id)",
    "$P/a.pl && $P/b.pl `id`",
    "$P/a.pl && $P/b.pl \$(date -d 'yesterday' +%F)",
    "$P/a.pl && ($P/b.pl)",
    "$P/a.pl && { $P/b.pl; }",
    "$P/a.pl && $P/b.pl #",
    "$P/a.pl && $P/b.pl <<EOF",
    "$P/a.pl && && $P/b.pl",
    "$P/a.pl &&",
    "&& $P/a.pl",
    "$P/a.pl&&$P/b.pl",
    "$P/a.pl &&$P/b.pl",
    "$P/a.pl &&& $P/b.pl",
    "$P/a.pl &&&& $P/b.pl",
    "$P/a.pl && $P/b.pl\n$P/c.pl",
    "$P/a.pl && $P/b.pl \\",
    "$P/a.pl && $P/b.pl 'unterminated",
    "$P/a.pl --x \"p && q\" && $P/b.pl",           # a quoted && next to a real one: refused, not guessed
    "$P/a.pl --x 'p && q' && $P/b.pl",
    "$P/a.pl --x \"p && $P/other.pl\"  && $P/b.pl",
    join( ' && ', ("$P/a.pl") x 11 ),
);
for my $cmd (@no) {
    ( my $shown = $cmd ) =~ s/\n/\\n/g;
    my ( $steps, $err ) = $script->chain_steps($cmd);
    ok( !$steps, "not migratable: $shown" );
    ok( length( $err // '' ), '  ...with a reason' );
    ok( !$script->permits($cmd), '  ...and the UI does not offer it' );
}

# the reason names the step
{
    my ( undef, $err ) = $script->chain_steps("$P/a.pl && $P/other.pl");
    like( $err, qr/^Step 2: .*approved list/, 'the error names the step that is not permitted' );
}

# a quoted '&&' is an argument; the real operator after it still splits
{
    my ($steps) = $script->chain_steps("$P/a.pl --x '&&' && $P/b.pl");
    is_deeply( $steps, [ "$P/a.pl --x '&&'", "$P/b.pl" ], "a quoted '&&' argument is kept, the real && splits" );
}

# A quoted && is one command, kept whole
{
    my ($steps) = $script->chain_steps("$P/a.pl --x \"p && q\"");
    is_deeply( $steps, [ "$P/a.pl --x \"p && q\"" ], 'a command with a quoted && stays one step' );
}

# empty policy: nothing migrates
{
    my $none = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script->new( { crontab => FakeCrontab->new( $ct, FakePlugin->new('') ) } );
    ok( !$none->permits("$P/a.pl && $P/b.pl"), 'with an empty policy no chain can be migrated' );
}

# --- the full migration: the rendered job is what the steps render to ----------------------------------
{
    my $sys = Config::Crontab->new();
    $sys->mode('block');
    my $env = Config::Crontab::Block->new();
    $env->lines( [ Config::Crontab::Env->new( -name => 'KOHA_CRON_PATH', -value => $dir ) ] );
    $sys->last($env);
    my $block = Config::Crontab::Block->new();
    $block->lines( [
        Config::Crontab::Comment->new( -data => '# nightly' ),
        Config::Crontab::Event->new( -datetime => '0 3 * * *', -command => "$P/a.pl --x \$(date +\\%F)   &&   $P/b.pl --confirm" ),
    ] );
    $sys->last($block);

    my $j       = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new( { crontab => FakeCrontab->new($sys) } );
    my $entry   = ( grep { !$_->{managed} && $_->{command} =~ /a\.pl/ } @{ $j->get_all_crontab_entries() } )[0];
    is( $entry->{command}, "$P/a.pl --x \$(date +%F)   &&   $P/b.pl --confirm", 'the system entry reads back with a plain %' );

    my ($steps) = $script->chain_steps( $entry->{command} );
    ( $steps, my $shape ) = $j->request_steps( { steps => $steps } );
    is( $shape, undef, 'the pieces pass the request shape rules' );
    my $check = $script->validate_steps( $steps, { schedule => $entry->{schedule}, entries => [], job_id => undef } );
    ok( $check->{valid}, 'every step passes the job gate' ) or diag $check->{error};

    my ( $fb, $fe ) = $j->find_unmanaged_entry( $sys, $entry->{schedule}, $entry->{command}, $entry->{comments} );
    ok( $fb, 'the original entry is found by its exact text' );
    $j->extract_event_from_block( $sys, $fb, $fe );
    $sys->last( $j->create_job_block( { id => 'm1', name => 'a + b', schedule => $entry->{schedule}, steps => $steps, enabled => 1 } ) );

    my ($migrated) = grep { $_->{id} eq 'm1' } @{ $j->get_plugin_managed_jobs($sys) };
    is_deeply( $migrated->{steps}, [ "$P/a.pl --x \$(date +%F)", "$P/b.pl --confirm" ], 'the migrated job has the two steps' );
    is( $migrated->{command}, "$P/a.pl --x \$(date +%F) && $P/b.pl --confirm", 'its line is the normalised chain' );
    is( $migrated->{chain_error}, undef, '...and it matches its steps' );
    my ($written) = grep { $_->command =~ /a\.pl/ } map { $_->select( -type => 'event' ) } $sys->blocks;
    like( $written->command, qr/\\%F\)/, 'the % is written escaped for cron' );
}

done_testing();
