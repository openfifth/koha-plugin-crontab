use Modern::Perl;
use Test::More;

# In a crontab line an unescaped % is a newline / stdin delimiter, so a
# command's logical '%' (as in "date +%F") has to be written "\%". The plugin
# escapes on write and unescapes on read, so everything above the file
# (validation, the UI, the API) sees and sends plain "%".

my $plugin_dir = $ENV{KOHA_PLUGIN_DIR} || '.';
unshift @INC, $plugin_dir;
unshift @INC, "$plugin_dir/Koha/Plugin/Com/OpenFifth/Crontab/lib";

require Config::Crontab;
use_ok('Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job');

package FakeCrontab;
sub new  { bless { ct => $_[1] }, $_[0] }
sub read { $_[0]{ct} }
package main;

sub reparse {
    my ($ct) = @_;
    my $copy = Config::Crontab->new();
    $copy->mode('block');
    $copy->read( -file => \ ( my $text = $ct->dump ) ) if 0;    # (read from string below)
    my $tmp = "/tmp/crontab-pct-$$.txt";
    open my $fh, '>', $tmp or die $!;
    print {$fh} $ct->dump;
    close $fh;
    $copy->read( -file => $tmp );
    unlink $tmp;
    return $copy;
}

my $ct  = Config::Crontab->new();
my $job = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new( { crontab => FakeCrontab->new($ct) } );

my @commands = (
    '$KOHA_CRON_PATH/x.pl --d $(date +%F)',
    '$KOHA_CRON_PATH/x.pl --where "dateexpiry < \'$(date +%F)\'" --confirm',
    '$KOHA_CRON_PATH/x.pl --like 50%',
    '$KOHA_CRON_PATH/x.pl 100%% sure',
    '$KOHA_CRON_PATH/x.pl %',
    '$KOHA_CRON_PATH/x.pl --a $(date +%Y%m%d) --b $(date +%H:%M)',
    '$KOHA_CRON_PATH/x.pl --where "dateexpiry < \'$(date -d \'-7 days\' +%F)\'" --confirm',
    '$KOHA_CRON_PATH/x.pl no percent here',
);

my $n = 0;
for my $command (@commands) {
    $n++;
    for my $enabled ( 1, 0 ) {
        my $block = $job->create_job_block( { id => "id$n$enabled", name => "J$n", schedule => '0 3 * * *', command => $command, enabled => $enabled } );

        my ($event) = $block->select( -type => 'event' );
        my $written = $event->command;
        unlike( $written, qr/(?<!\\)%/, "no unescaped % reaches the crontab line: $command" );
        is( ( $written =~ tr/%// ), ( $command =~ tr/%// ), '...every % is still there, just escaped' );

        my $fresh = Config::Crontab->new();
        $fresh->mode('block');
        $fresh->last($block);
        my $back = reparse($fresh);

        my ($read) = grep { $_->{id} eq "id$n$enabled" } @{ $job->get_plugin_managed_jobs($back) };
        is( $read->{command}, $command, "round trip (enabled=$enabled): read back as written" );
        is( $read->{enabled}, $enabled, '...with its enabled state' );

        my ($entry) = grep { ( $_->{id} // '' ) eq "id$n$enabled" } @{ $job->get_all_crontab_entries($back) };
        is( $entry->{command}, $command, '...and in the all-entries view' );
    }
}

# Saving a job read from the file must not double-escape
my $block = $job->create_job_block( { id => 'rt', name => 'RT', schedule => '0 3 * * *', command => '$KOHA_CRON_PATH/x.pl --d $(date +%F)' } );
my $fresh = Config::Crontab->new();
$fresh->mode('block');
$fresh->last($block);
my $again = reparse($fresh);
my ($found) = grep { $job->parse_job_metadata($_) } $again->blocks;
$job->update_job_block( $found, { name => 'RT2' } );
my ($ev) = $found->select( -type => 'event' );
like( $ev->command, qr{--d \$\(date \+\\%F\)$}, 'an update that leaves the command alone keeps a single \\% (no double escaping)' );
is( ( $job->get_plugin_managed_jobs($again) )->[0]{command}, '$KOHA_CRON_PATH/x.pl --d $(date +%F)', '...and it still reads back as written' );

# System (unmanaged) entries: \% in the file is shown as % and found again by that text
my $sys = Config::Crontab->new();
$sys->mode('block');
my $b = Config::Crontab::Block->new();
$b->lines( [ Config::Crontab::Comment->new( -data => '# system' ), Config::Crontab::Event->new( -datetime => '0 4 * * *', -command => '/usr/bin/tool --d $(date +\%F)' ) ] );
$sys->last($b);
my $sysjob = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new( { crontab => FakeCrontab->new($sys) } );
my ($entry) = @{ $sysjob->get_all_crontab_entries() };
is( $entry->{command}, '/usr/bin/tool --d $(date +%F)', 'a system entry\'s \\% is shown as %' );
my ( $fb, $fe ) = $sysjob->find_unmanaged_entry( $sys, '0 4 * * *', '/usr/bin/tool --d $(date +%F)', ['# system'] );
ok( $fb, '...and found again by that text (migrating it works)' );

# The shape rule: the caller never escapes
for my $bad ( '$KOHA_CRON_PATH/x.pl --d \%F', '$KOHA_CRON_PATH/x.pl --d $(date +\%F)', '$KOHA_CRON_PATH/x.pl \\\\%' ) {
    my $r = $job->validate_job_fields( { command => $bad } );
    ok( !$r->{valid}, "refuses a command with a backslash before %: $bad" );
    like( $r->{error}, qr/\\%|escape/i, '...saying why' );
}
ok( $job->validate_job_fields( { command => '$KOHA_CRON_PATH/x.pl --d $(date +%F)' } )->{valid}, 'a plain % is fine' );

# The newline rule still holds with % around
ok( !$job->validate_job_fields( { command => "x.pl %\n* * * * * id" } )->{valid}, 'a newline next to % is still refused' );

done_testing();
