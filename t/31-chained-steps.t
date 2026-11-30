use Modern::Perl;
use Test::More;
use File::Temp qw(tempdir);

# A job may run several allow-listed commands in order, each only if the one
# before succeeded. The chain is an explicit list of steps recorded in the job
# block (# @step-N); the plugin renders the " && " joins itself. A string
# that contains && is still refused as a command, every step is checked on
# its own, and a line that does not match its recorded steps is never trusted.

my $plugin_dir = $ENV{KOHA_PLUGIN_DIR} || '.';
unshift @INC, $plugin_dir;
unshift @INC, "$plugin_dir/Koha/Plugin/Com/OpenFifth/Crontab/lib";

require Config::Crontab;
use_ok('Koha::Plugin::Com::OpenFifth::Crontab::Cron::File');
use_ok('Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job');
use_ok('Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script');
use_ok('Koha::Plugin::Com::OpenFifth::Crontab::Cron::Backup');

{
    no warnings 'redefine';
    *Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script::_server_policy_text = sub { return };
}

package FakePlugin;
sub new           { my ( $c, %a ) = @_; bless {%a}, $c }
sub mbf_dir       { $_[0]{dir} }
sub retrieve_data { my ( $s, $k ) = @_; return $s->{data}{$k} }
package main;

my $dir  = tempdir( CLEANUP => 1 );
my $cron = "$dir/crontab";
my $bin  = "$dir/bin";
mkdir $bin;

sub write_file { my ( $f, $text ) = @_; open my $fh, '>', $f or die $!; print {$fh} $text; close $fh }

write_file( "$bin/delete_patrons.pl",          "#!/usr/bin/perl\nuse Getopt::Long;\nGetOptions( 'confirm' => \\\$c );\n" );
write_file( "$bin/update_patrons_category.pl", "#!/usr/bin/perl\nuse Getopt::Long;\nGetOptions( 'confirm' => \\\$c );\n" );
write_file( "$bin/approved.pl",                "#!/usr/bin/perl\nuse Getopt::Long;\nGetOptions( 'x' => \\\$x );\n" );
write_file( "$bin/evil.pl",                    "#!/usr/bin/perl\n" );
write_file( "$bin/nonrep.pl",                  "#!/usr/bin/perl\n" );
write_file( "$bin/hours.pl",                   "#!/usr/bin/perl\n" );
write_file( "$bin/strict.pl",                  "my \$opt = Koha::Script->describe_options( '%c %o', [ 'hours|h=i', 'hours', { required => 1 } ] );\n" );
write_file( "$bin/needs_arg.pl",               "my \$opt = Koha::Script->describe_options( '%c %o dir', [ 'v', 'v' ], { args => { min => 1, name => 'dir' } } );\n" );

my $policy = join '', "scripts:\n", map {"  - path: $_\n"} qw(delete_patrons.pl update_patrons_category.pl approved.pl strict.pl needs_arg.pl);
$policy .= "  - path: nonrep.pl\n    non_repeatable: true\n  - path: hours.pl\n    allowed_hours: '1-5'\n";

my $plugin = FakePlugin->new( dir => $dir, data => { script_policy => $policy, backup_retention => 50 } );
my $file   = Koha::Plugin::Com::OpenFifth::Crontab::Cron::File->new( { plugin => $plugin, cron_file => $cron, lockfile => "$dir/lock" } );
my $job    = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new( { crontab => $file } );
my $script = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script->new( { crontab => $file } );
my $backup = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Backup->new( { crontab => $file, job => $job, script => $script } );

my $header = "KOHA_CRON_PATH=$bin\n\n";
write_file( $cron, $header );

my $P  = '$KOHA_CRON_PATH';
my $S1 = "$P/delete_patrons.pl --category_code GS --expired_before \$(date +%F) --confirm";
my $S2 = "$P/update_patrons_category.pl --from=GS --to=EXPST --where \"dateexpiry < '\$(date +%F)'\" --confirm";

# ---------------------------------------------------------------------------------------
# Request shape: command XOR steps
# ---------------------------------------------------------------------------------------
{
    my ( $steps, $err ) = $job->request_steps( { command => "  $P/approved.pl  " } );
    is_deeply( $steps, ["$P/approved.pl"], 'command alone: one step, trimmed' );
    is( $err, undef, '...no error' );

    ( $steps, $err ) = $job->request_steps( { steps => [ " $S1 ", $S2 ] } );
    is_deeply( $steps, [ $S1, $S2 ], 'steps alone: kept in order, each trimmed' );

    # Clients (and the old UI) wrote the cron escape themselves: "\%" is taken as the plain "%"
    ( $steps, $err ) = $job->request_steps( { command => "$P/approved.pl --d \$(date +\\%F)" } );
    is_deeply( $steps, ["$P/approved.pl --d \$(date +%F)"], 'a percent escaped the old way (\\%) is accepted as a plain %' );
    ( $steps, $err ) = $job->request_steps( { steps => [ "$P/approved.pl --like 50\\%" ] } );
    is_deeply( $steps, ["$P/approved.pl --like 50%"], '...in steps too' );

    ( $steps, $err ) = $job->request_steps( {} );
    is( $steps, undef, 'neither: nothing to check' );
    is( $err,   undef, '...and no error (the caller decides whether that is allowed)' );

    for my $case (
        [ 'both command and steps',      { command => 'a', steps => ['a'] } ],
        [ 'steps not an array',          { steps => "a" } ],
        [ 'steps as an object',          { steps => { 1 => 'a' } } ],
        [ 'empty steps',                 { steps => [] } ],
        [ 'a blank step',                { steps => [ $S1, '   ' ] } ],
        [ 'an empty-string step',        { steps => [ $S1, '' ] } ],
        [ 'a null step',                 { steps => [ $S1, undef ] } ],
        [ 'a nested step',               { steps => [ $S1, [$S2] ] } ],
        [ 'an object step',              { steps => [ $S1, { c => $S2 } ] } ],
        [ 'a step with a newline',       { steps => [ $S1, "$S2\n* * * * * id" ] } ],
        [ 'a step with a carriage return', { steps => [ $S1, "$S2\r* * * * * id" ] } ],
        [ 'a step with a NUL',           { steps => [ $S1, "$S2\0" ] } ],
        [ 'a step with a doubled backslash before %', { steps => [ $S1, "$P/approved.pl \\\\%F" ] } ],
        [ 'too many steps',              { steps => [ ($S1) x 11 ] } ],
        [ 'a step that is too long',     { steps => [ "$P/approved.pl " . ( 'x' x 4100 ) ] } ],
        )
    {
        my ( $name, $body ) = @$case;
        ( $steps, $err ) = $job->request_steps($body);
        ok( !$steps && length( $err // '' ), "refused: $name" ) or diag explain [ $steps, $err ];
    }
    ok( ( $job->request_steps( { steps => [ ($S1) x 10 ] } ) )[0], 'ten steps is the limit and is fine' );
}

# ---------------------------------------------------------------------------------------
# Block shape and round trip
# ---------------------------------------------------------------------------------------
sub chain_block {
    my (%o) = @_;
    return $job->create_job_block( { id => 'c1', name => 'Friday expiry', schedule => '0 21 * * 5', %o } );
}

sub reread {
    my ($block) = @_;
    my $ct = Config::Crontab->new();
    $ct->mode('block');
    $ct->last($block);
    write_file( "$dir/candidate", $ct->dump );
    my $copy = Config::Crontab->new();
    $copy->mode('block');
    $copy->read( -file => "$dir/candidate" );
    return $copy;
}

{
    my $block = chain_block( steps => [ $S1, $S2 ] );
    my $text  = $block->dump;

    like( $text, qr/^# \@step-1: \Q$S1\E$/m, 'step 1 is recorded in the block' );
    like( $text, qr/^# \@step-2: \Q$S2\E$/m, 'step 2 is recorded in the block' );
    like( $text, qr/^0 21 \* \* 5 \S+delete_patrons\.pl .*--confirm && \S+update_patrons_category\.pl .*--confirm$/m, 'the event line joins the steps with &&' );
    my ($event_line) = $text =~ /^(0 21 .*)$/m;
    unlike( $event_line, qr/(?<!\\)%/, 'no unescaped % in the event line' );
    is( scalar( () = $event_line =~ /\\%F/g ), 2, '...both dates are written \\%F' );
    is( scalar( () = $event_line =~ /&&/g ), 1, 'one && for two steps' );

    my $back = $job->get_plugin_managed_jobs( reread($block) );
    is( scalar @$back, 1, 'read back as one job' );
    is_deeply( $back->[0]{steps}, [ $S1, $S2 ], 'steps round trip exactly, % and quotes included' );
    is( $back->[0]{command}, join( ' && ', $S1, $S2 ), 'command is the rendered chain' );
    is( $back->[0]{chain_error}, undef, '...which matches its steps' );
}

{
    my $block = chain_block( steps => [$S1] );
    my $text = $block->dump;
    unlike( $text, qr/\@step-/, 'a one-step "chain" is a plain command: no step metadata' );
    my $back = $job->get_plugin_managed_jobs( reread($block) )->[0];
    is_deeply( $back->{steps}, [$S1], '...and still reads as one step' );
}

{
    my $block = chain_block( command => "$P/approved.pl --x" );
    my $back  = $job->get_plugin_managed_jobs( reread($block) )->[0];
    is_deeply( $back->{steps}, ["$P/approved.pl --x"], 'a single-command job (the old shape) reads as one step' );
    is( $back->{command},     "$P/approved.pl --x", '...command unchanged' );
    is( $back->{chain_error}, undef,                  '...no chain error' );
}

# the last line of defence in create_job_block
for my $bad ( [ $S1, "$S2\n* * * * * id" ], [ $S1, '' ], [ $S1, " $S2" ], [ ($S1) x 11 ], [], [ $S1, \'x' ] ) {
    ok( !eval { chain_block( steps => $bad ); 1 }, 'create_job_block refuses malformed steps' );
}

# ---------------------------------------------------------------------------------------
# Tampering: the line must be exactly what the recorded steps render to
# ---------------------------------------------------------------------------------------
sub tampered {
    my ( $edit, %o ) = @_;
    my $text = chain_block( steps => [ $S1, $S2 ], %o )->dump;
    $edit->( \$text );
    write_file( "$dir/candidate", "$text\n" );
    my $ct = Config::Crontab->new();
    $ct->mode('block');
    $ct->read( -file => "$dir/candidate" );
    return $job->get_plugin_managed_jobs($ct)->[0];
}

like( tampered( sub { ${ $_[0] } =~ s/(update_patrons_category\.pl)/$1 --extra/ } )->{chain_error} // '', qr/./, 'a hand-edited event line no longer matches its steps' );
like( tampered( sub { ${ $_[0] } =~ s/ && / ; id ; / } )->{chain_error} // '', qr/./, '... swapping && for ; is caught' );
like( tampered( sub { ${ $_[0] } =~ s/ && .*$/ && \/bin\/sh -c evil/m } )->{chain_error} // '', qr/./, '... replacing the second command is caught' );
like( tampered( sub { ${ $_[0] } =~ s/^# \@step-2:.*\n//m } )->{chain_error} // '', qr/./, 'a missing step comment is caught' );
like( tampered( sub { ${ $_[0] } =~ s/^# \@step-1:/# \@step-3:/m } )->{chain_error} // '', qr/./, 'a gap in the step numbers is caught' );
like( tampered( sub { ${ $_[0] } =~ s/^(# \@step-2:.*\n)/$1# \@step-2: $P\/evil.pl\n/m } )->{chain_error} // '', qr/./, 'a repeated step number cannot add a command' );
like( tampered( sub { ${ $_[0] } =~ s/^(# \@step-2:.*\n)/$1# \@step-3: $P\/evil.pl\n/m } )->{chain_error} // '', qr/./, 'an extra recorded step the line does not run is caught' );
is( tampered( sub { } )->{chain_error}, undef, 'the untouched block is fine (control)' );

# a hand-written line with && and no steps is just a command with unsupported syntax
{
    my $j = tampered( sub { ${ $_[0] } =~ s/^# \@step-\d.*\n//mg } );
    is_deeply( $j->{steps}, [ $j->{command} ], 'no step comments: the whole line is the one "step"' );
    ok( !$script->validate_command( $j->{command} )->{valid}, '...which is refused as a command (&&)' );
}

# ---------------------------------------------------------------------------------------
# The gate: every step, individually
# ---------------------------------------------------------------------------------------
sub gate {
    my ( $steps, %o ) = @_;
    return $script->validate_steps( $steps, { schedule => '0 21 * * 5', entries => [], %o } );
}

ok( gate( [ $S1, $S2 ] )->{valid}, 'the customer chain passes' ) or diag explain gate( [ $S1, $S2 ] );
ok( gate( ["$P/approved.pl"] )->{valid}, 'a single step passes' );
is( scalar @{ gate( [ $S1, $S2 ] )->{validations} }, 2, '...one validation per step' );

my %reject = (
    'second step is not allow-listed'      => [ $S1, "$P/evil.pl" ],
    'first step is not allow-listed'       => [ "$P/evil.pl", $S2 ],
    'second step is not a script at all'   => [ $S1, 'touch /tmp/pwned' ],
    'second step is an absolute system command' => [ $S1, '/bin/sh -c id' ],
    'second step chains with ;'            => [ $S1, "$P/approved.pl ; id" ],
    'first step has a trailing &&'         => [ "$S1 &&", $S2 ],
    'step with && inside'                  => [ "$P/approved.pl && $P/approved.pl" ],
    'step with ||'                         => [ $S1, "$P/approved.pl || id" ],
    'step with a pipe'                     => [ $S1, "$P/approved.pl | sh" ],
    'step with a background &'             => [ "$P/approved.pl &", $S2 ],
    'step with a subshell'                 => [ $S1, "($P/approved.pl)" ],
    'step with $(id)'                      => [ $S1, "$P/approved.pl \$(id)" ],
    'step with backticks'                  => [ $S1, "$P/approved.pl `id`" ],
    'step with a date flag'                => [ $S1, "$P/approved.pl \$(date -d tomorrow +%F)" ],
    'step ending in a comment'             => [ "$P/approved.pl #", $S2 ],
    'step with an unterminated quote'      => [ "$P/approved.pl 'x", "$P/approved.pl y'" ],
    'step with an unterminated dquote'     => [ "$P/approved.pl \"x", "y\" $P/approved.pl" ],
    'step with a trailing backslash'       => [ "$P/approved.pl \\", $S2 ],
    'step with a dangling redirection'     => [ "$P/approved.pl >", $S2 ],
    'step with a here-doc'                 => [ $S1, "$P/approved.pl <<EOF" ],
    'step with a newline'                  => [ $S1, "$P/approved.pl\n$P/evil.pl" ],
    'step missing a required option'       => [ $S1, "$P/strict.pl" ],
    'step missing a required argument'     => [ $S1, "$P/needs_arg.pl" ],
    'step outside its allowed hours'       => [ $S1, "$P/hours.pl" ],
    'non-repeatable script twice'          => [ "$P/nonrep.pl", "$P/nonrep.pl" ],
    'non-repeatable script twice, other args' => [ "$P/nonrep.pl --a", "$P/nonrep.pl --b" ],
    'empty chain'                          => [],
    'no chain'                             => undef,
    'a hole in the chain'                  => [ $S1, undef, $S2 ],
    'a blank step'                         => [ $S1, '' ],
);
for my $name ( sort keys %reject ) {
    my $r = gate( $reject{$name} );
    ok( !$r->{valid}, "rejects: $name" );
    ok( length( $r->{error} // '' ), '  ...with an error' );
}

{
    my $r = gate( [ $S1, "$P/evil.pl" ] );
    like( $r->{error}, qr/^Step 2: .*approved list/, 'the error says which step failed' );
    $r = gate( [ "$P/strict.pl", $S2 ] );
    like( $r->{error}, qr/^Step 1: .*hours/, '...for policy errors too' );
    $r = gate( ["$P/evil.pl"] );
    unlike( $r->{error}, qr/^Step/, 'a single command keeps its plain, unnumbered error' );
}

ok( gate( [ $S1, "$P/update_patrons_category.pl --from=GS --to=EXPST --where \"dateexpiry < '\$(date -d '-7 days' +%F)'\" --confirm" ] )->{valid}, 'a step using date arithmetic passes' );
ok( gate( [ "$P/strict.pl --hours 3", $S2 ] )->{valid}, 'a step that supplies its required option passes' );
ok( gate( [ "$P/needs_arg.pl d", $S2 ] )->{valid},       '...and one that supplies its argument' );
ok( gate( [ "$P/hours.pl", $S2 ], schedule => '0 3 * * *' )->{valid}, '...and one scheduled inside its hours' );
ok( gate( [ "$P/nonrep.pl", $S2 ] )->{valid},             'a non-repeatable script once in a chain is fine' );

# Non-repeatable across jobs: another job already runs it, as a step of a chain
{
    my $entries = [ { id => 'other', schedule => '0 1 * * *', command => "$S1 && $P/nonrep.pl --y" } ];
    my $r = gate( [ $S1, "$P/nonrep.pl" ], entries => $entries );
    ok( !$r->{valid}, 'a non-repeatable script already used as a step of another job is refused' );
    like( $r->{error}, qr/non-repeatable/, '...saying why' );
    ok( gate( [ $S1, "$P/nonrep.pl" ], entries => $entries, job_id => 'other' )->{valid}, '...unless that is this very job' );
}

# soft mode (an unrelated edit of an old job that no longer resolves)
{
    my $r = $script->validate_steps( ["$P/evil.pl"], { schedule => '0 3 * * *', entries => [], soft => 1 } );
    ok( $r->{valid}, 'soft: a step that no longer resolves does not block an unrelated edit' );
    $r = $script->validate_steps( [ $S1, "$P/strict.pl" ], { schedule => '0 3 * * *', entries => [], soft => 1 } );
    ok( !$r->{valid}, 'soft: but policy still applies to steps that do resolve' );
}

# ---------------------------------------------------------------------------------------
# Restore: Cron::Backup::restore_errors applies the same rules to every step
# ---------------------------------------------------------------------------------------
sub candidate {
    my ($text) = @_;
    my $ct = Config::Crontab->new();
    $ct->mode('block');
    write_file( "$dir/candidate", $text );
    $ct->read( -file => "$dir/candidate" );
    return $ct;
}

sub chain_text {
    my ( $id, $steps, %o ) = @_;
    my $block = $job->create_job_block( { id => $id, name => "Chain $id", schedule => '0 21 * * 5', steps => $steps, %o } );
    return $block->dump . "\n";
}

sub errors_for { my ( $text, $current ) = @_; return $backup->restore_errors( candidate($text), candidate( $current // $header ) ) }

is( errors_for( $header . chain_text( 'r1', [ $S1, $S2 ] ) ), undef, 'a version with a valid chain can be restored' );

my $e = errors_for( $header . chain_text( 'r2', [ $S1, "$P/evil.pl" ] ) );
like( $e, qr/can't be restored.*Step 2.*approved list/s, 'a chain whose second step is not permitted blocks the restore' );

$e = errors_for( $header . chain_text( 'r3', [ "$P/strict.pl", $S2 ] ) );
like( $e, qr/Step 1.*hours/s, 'a step missing a required option blocks the restore' );

$e = errors_for( $header . chain_text( 'r4', [ "$P/nonrep.pl", "$P/nonrep.pl" ] ) );
like( $e, qr/non-repeatable/, 'a non-repeatable script twice blocks the restore' );

is( errors_for( $header . chain_text( 'r5', [ $S1, "$P/evil.pl" ], enabled => 0 ) ), undef, 'a disabled chain only needs well-formed fields (enabling re-checks)' );

{
    # a version whose line was edited by hand after the steps were recorded
    ( my $text = chain_text( 'r6', [ $S1, $S2 ] ) ) =~ s/update_patrons_category\.pl/evil.pl/;
    $e = errors_for( $header . $text );
    like( $e, qr/'Chain r6'.*(steps|match)/si, 'an enabled job whose line does not match its steps blocks the restore' );
    ( my $injected = chain_text( 'r7', [ $S1, $S2 ] ) ) =~ s/ && / ; id ; /;
    ok( defined errors_for( $header . $injected ), '...as does one with ; swapped in for &&' );
}

# unmanaged system entries with && are the system's own and restore as they were
is( errors_for( $header . "# system\n0 4 * * * /usr/bin/a && /usr/bin/b\n\n" . chain_text( 'r1', [ $S1, $S2 ] ) ), undef, 'system entries are untouched by the chain rules' );

done_testing();
