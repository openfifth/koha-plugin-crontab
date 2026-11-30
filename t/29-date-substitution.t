use Modern::Perl;
use Test::More;
use File::Temp qw(tempdir);

# $(date +FORMAT) is the only command substitution a job command may contain.
# It is a closed grammar, not general substitution: these tests pin down what
# is accepted and, more importantly, the many near-misses that must not be.

my $plugin_dir = $ENV{KOHA_PLUGIN_DIR} || '.';
unshift @INC, $plugin_dir;
unshift @INC, "$plugin_dir/Koha/Plugin/Com/OpenFifth/Crontab/lib";

require Config::Crontab;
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
open my $fh, '>', "$dir/approved.pl" or die $!;
print {$fh} "#!/usr/bin/perl\n";
close $fh;

my $ct = Config::Crontab->new();
my $b  = Config::Crontab::Block->new();
$b->lines( [ Config::Crontab::Env->new( -name => 'KOHA_CRON_PATH', -value => $dir ) ] );
$ct->last($b);
my $script = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script->new( { crontab => FakeCrontab->new( $ct, FakePlugin->new("scripts:\n  - path: approved.pl\n") ) } );

my $p = '$KOHA_CRON_PATH/approved.pl';

# --- accepted -----------------------------------------------------------------
my @good = (
    "$p --expired_before \$(date +%F) --confirm",
    "$p --expired_before=\$(date +%F) --confirm",
    "$p --where \"dateexpiry < '\$(date +%F)'\" --confirm",
    "$p --stamp \"\$(date +%Y%m%d%H%M%S)\"",
    "$p --d \$(date +%d/%m/%Y)",
    "$p --d \$(date +%Y.%m.%d_%H:%M)",
    "$p --epoch \$(date +%s)",
    "$p --a \$(date +%F)\$(date +%T)",
    "$p --out /var/log/koha/run-\$(date +%F).log",
    "$p >> /var/log/koha/run-\$(date +%F).log 2>&1",
    "$p a#b",
    # date arithmetic: -d '+/-N unit', one fixed spelling
    "$p --from \$(date -d '-7 days' +%F)",
    "$p --from=\$(date -d '-7 days' +%F) --confirm",
    "$p --from \"\$(date -d '-7 days' +%F)\"",
    "$p --where \"dateexpiry < '\$(date -d '-7 days' +%F)'\" --confirm",
    "$p --from \$(date -d '+30 days' +%Y-%m-%d)",
    "$p --from \$(date -d '-1 day' +%F)",
    "$p --from \$(date -d '-2 weeks' +%F)",
    "$p --from \$(date -d '-1 month' +%F)",
    "$p --from \$(date -d '-3 years' +%F)",
    "$p --from \$(date -d '-9999 days' +%s)",
    "$p --a \$(date -d '-7 days' +%F)\$(date +%T)",
);
for my $cmd (@good) {
    my $r = $script->validate_command($cmd);
    ok( $r->{valid}, "accepts: $cmd" ) or diag( $r->{error} );
}

my $parsed = $script->parse_command(qq{a.pl --where "dateexpiry < '\$(date +%F)'" --confirm});
is_deeply( $parsed->{words}, [ 'a.pl', '--where', q{dateexpiry < '$(date +%F)'}, '--confirm' ], 'the token stays in its word, quotes resolved around it' );

# --- rejected: flags, other commands, nesting, odd formats ----------------------------------
my @bad = (
    # no flags of any kind, no -d
    "$p --d \$(date)",
    "$p --d \$(date +%F -d tomorrow)",
    "$p --d \$(date -d tomorrow +%F)",
    "$p --d \$(date -d'now' +%F)",
    "$p --d \$(date --date=yesterday +%F)",
    "$p --d \$(date -u +%F)",
    "$p --d \$(date -f /etc/passwd +%F)",
    "$p --d \$(date -I)",
    "$p --d \$(date +%F x)",
    "$p --d \$(date +%F  )",
    "$p --d \$(date  +%F)",
    "$p --d \$( date +%F)",
    "$p --d \$(date\t+%F)",
    "$p --d \$(date+%F)",
    "$p --d \$(DATE +%F)",
    "$p --d \$(/bin/date +%F)",
    "$p --d \$(id)",
    "$p --d \$(echo +%F)",
    # chaining / nesting out of the substitution
    "$p --d \$(date +%F;id)",
    "$p --d \$(date +%F|id)",
    "$p --d \$(date +%F&&id)",
    "$p --d \$(date +%F)\$(id)",
    "$p --d \$(date +%F) \$(id)",
    "$p --d \"\$(date +%F)\$(id)\"",
    "$p --d \"\$(date +%F; id)\"",
    "$p --d \$(date +\$(id))",
    "$p --d \$(date +%\$(id))",
    "$p --d \$(date +%F`id`)",
    "$p --d \$(date +%F\$(date +%T))",
    "$p --d \$((1+1))",
    "$p --d \$(date +%F",
    "$p --d \"\$(date +%F\"",
    "$p --d \$(date +%F))",
    # quoting tricks inside the format
    "$p --d \$(date +\"%F\")",
    "$p --d \$(date +'%F')",
    "$p --d \$(date +%F\\ x)",
    "$p --d \$(date +%F\"x\")",
    "$p --d \$(date +%F>/tmp/x)",
    "$p --d \$(date +%F<x)",
    "$p --d \$(date +%F\$IFS)",
    "$p --d \$(date +%F\\))",
    # formats beyond the strict set
    "$p --d \$(date +%e)",
    "$p --d \$(date +%k)",
    "$p --d \$(date +%c)",
    "$p --d \$(date +%x)",
    "$p --d \$(date +%X)",
    "$p --d \$(date +%n)",
    "$p --d \$(date +%t)",
    "$p --d \$(date +%%)",
    "$p --d \$(date +%-d)",
    "$p --d \$(date +%_d)",
    "$p --d \$(date +%Ed)",
    "$p --d \$(date +%a)",
    "$p --d \$(date +%z)",
    "$p --d \$(date +%)",
    "$p --d \$(date +)",
    "$p --d \$(date +F)",
    "$p --d \$(date +-%F)",
    "$p --d \$(date +x%F)",
    "$p --d \$(date +%F*)",
    "$p --d \$(date +%F?)",
    "$p --d \$(date +%F{a,b})",
    "$p --d \$(date +%F~)",
    "$p --d \$(date +%F=x)",
    "$p --d \$(date +%F#)",
    # date arithmetic: only -d '[+-]N unit' followed by +FORMAT
    "$p --d \$(date -d '7 days ago' +%F)",
    "$p --d \$(date -d '7 days' +%F)",
    "$p --d \$(date -d '-7 days ago' +%F)",
    "$p --d \$(date -d \"-7 days\" +%F)",
    "$p --d \$(date -d -7days +%F)",
    "$p --d \$(date -d '-7days' +%F)",
    "$p --d \$(date -d '-7  days' +%F)",
    "$p --d \$(date -d ' -7 days' +%F)",
    "$p --d \$(date -d '-7 days ' +%F)",
    "$p --d \$(date -d '- 7 days' +%F)",
    "$p --d \$(date -d '-7 DAYS' +%F)",
    "$p --d \$(date -d '-7 hours' +%F)",
    "$p --d \$(date -d '-7 minutes' +%F)",
    "$p --d \$(date -d '-7 seconds' +%F)",
    "$p --d \$(date -d '-7 fortnights' +%F)",
    "$p --d \$(date -d '-7 weekdays' +%F)",
    "$p --d \$(date -d '-0x7 days' +%F)",
    "$p --d \$(date -d '-1e3 days' +%F)",
    "$p --d \$(date -d '-12345 days' +%F)",
    "$p --d \$(date -d '-7 days' -d '-1 day' +%F)",
    "$p --d \$(date -d '-7 days' -u +%F)",
    "$p --d \$(date -u -d '-7 days' +%F)",
    "$p --d \$(date -d '-7 days' -f /etc/passwd +%F)",
    "$p --d \$(date -d '-7 days' --iso-8601)",
    "$p --d \$(date -d '-7 days' +%F x)",
    "$p --d \$(date -d '-7 days')",
    "$p --d \$(date -d '-7 days' +)",
    "$p --d \$(date -d '-7 days' +%e)",
    "$p --d \$(date -d '-7 days' +%c)",
    "$p --d \$(date -d '-7 days' +\"%F\")",
    "$p --d \$(date -d '-7 days' +%F;id)",
    "$p --d \$(date -d '-7 days' +%F|id)",
    "$p --d \$(date -d '-7 days'+%F)",
    "$p --d \$(date -d'-7 days' +%F)",
    "$p --d \$(date -d  '-7 days' +%F)",
    "$p --d \$(date --date='-7 days' +%F)",
    "$p --d \$(date --date '-7 days' +%F)",
    "$p --d \$(date -d 'yesterday' +%F)",
    "$p --d \$(date -d 'now' +%F)",
    "$p --d \$(date -d '\@0' +%F)",
    "$p --d \$(date -d '-7 days; id' +%F)",
    "$p --d \$(date -d '-7 days \$(id)' +%F)",
    "$p --d \$(date -d '-7 days `id`' +%F)",
    "$p --d \$(date -d '\$(id)' +%F)",
    "$p --d \$(date -d 'TZ=\"Pacific/Auckland\" -7 days' +%F)",
    "$p --d \$(date -d '-7 days' '-1 day' +%F)",
    "$p --d \$(date -d '-7 days -1 day' +%F)",
    "$p --d \$(date -d '-7 days' +%F\$(id))",
    "$p --d \$(date -d '-7 days\\' +%F)",
    "$p --d \$(date -d '-7 days +%F)",
    "$p --d \$(date -d \\'-7 days\\' +%F)",
    # single quotes around the whole token would not expand it
    "$p --from '\$(date -d '-7 days' +%F)'",
    "$p --from '\$(date -d \\'-7 days\\' +%F)'",
    # the dated token is still a value
    "\$(date -d '-7 days' +%F) --x",
    "$p --\$(date -d '-7 days' +%s)=1",
    "$p -\$(date -d '-7 days' +%s)",
    # the token is a value, never an option name or the script
    "\$(date +%F) --x",
    "\$(date +%F)$p",
    "$p --\$(date +%s)=1",
    "$p -\$(date +%s)",
    "$p --\$(date +%s)",
    # single quotes do not expand in sh: a quoted token would run literally
    "$p --where '\$(date +%F)'",
    "$p --where 'dateexpiry < \$(date +%F)'",
    # still-unsafe things next to a good token
    "$p --d \$(date +%F) ; id",
    "$p --d \$(date +%F) && id",
    "$p --d \$(date +%F) | sh",
    "$p --d \$(date +%F) # && id",
    "$p --d \$(date +%F)\n* * * * * id",
    "$p --d \\\$(date +%F)",
);
for my $cmd (@bad) {
    my $r = $script->validate_command($cmd);
    ( my $shown = $cmd ) =~ s/\n/\\n/g;
    $shown =~ s/\t/\\t/g;
    ok( !$r->{valid}, "rejects: $shown" );
}

# --- reasons are useful ------------------------------------------------------------------------------------
like( $script->validate_command("$p --where '\$(date +%F)'")->{error}, qr/single quote/i, 'single-quoted token: the error says single quotes do not expand' );
like( $script->validate_command("$p --d \$(date -d x +%F)")->{error}, qr/date/i,           'date flags: the error names the date grammar' );
like( $script->validate_command("$p --d \$(date -d '7 days ago' +%F)")->{error}, qr/-d '-N|-7 days|date/i, '7 days ago: the error points at the allowed form' );
like( $script->validate_command("$p --x #y")->{error},                qr/comment/i,        'a word starting with # is refused as a comment' );

# --- other command substitution is still refused ---------------------------------------------------------------
for my $cmd ( "$p \$(id)", "$p `id`", "$p \"\$(id)\"", "$p \$(date)" ) {
    ok( !$script->validate_command($cmd)->{valid}, "still refuses: $cmd" );
}

done_testing();
