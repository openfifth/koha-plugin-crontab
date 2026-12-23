# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Copyright 2026 Open Fifth

use Modern::Perl;
use Test::More;
use FindBin qw($Bin);

use lib "$Bin/..";
use lib "$Bin/../lib";

BEGIN {
    eval { require Koha::Database; require C4::Context; require C4::Auth; 1 }
        or plan skip_all => 'Koha is not available';
}

use_ok('Koha::Plugin::Com::OpenFifth::Crontab');
use_ok('Koha::Plugin::Com::OpenFifth::Crontab::Cron::Access');

my $plugin_module = 'Koha::Plugin::Com::OpenFifth::Crontab';
my $access        = 'Koha::Plugin::Com::OpenFifth::Crontab::Cron::Access';

# --- the rules a plugin's permissions must follow -------------------------------
my @permissions = @Koha::Plugin::Com::OpenFifth::Crontab::PERMISSIONS;
my %reserved    = %Koha::Plugin::Com::OpenFifth::Crontab::RESERVED_PERMISSIONS;
is( scalar @permissions, 1, 'the plugin declares one permission' );
my $code = $permissions[0]->{code};
is( $code, 'crontab_edit', 'it is crontab_edit' );
is( $code, $Koha::Plugin::Com::OpenFifth::Crontab::Cron::Access::WRITE_PERMISSION, 'Cron::Access checks the declared code' );
ok( !$reserved{$code}, 'it is not one of Koha\'s own plugin permissions' );
ok( $permissions[0]->{description}, 'it has a description' );
ok( $plugin_module->can($code), 'it names a method of the plugin, which is what run.pl checks' );

my $schema = Koha::Database->new->schema;
my $dbh    = C4::Context->dbh;
$schema->storage->txn_begin;

my $plugin = $plugin_module->new( { enable_plugins => 1 } );
my ($bit) = $dbh->selectrow_array(q{SELECT bit FROM userflags WHERE flag = 'plugins'});

sub permission_count {
    return $dbh->selectrow_array( q{SELECT COUNT(*) FROM permissions WHERE module_bit = ? AND code = ?}, undef, $bit, $code );
}

sub make_staff {
    my ( $userid, %args ) = @_;
    $dbh->do(
        q{INSERT INTO borrowers (surname, firstname, cardnumber, userid, flags, branchcode, categorycode) VALUES (?, 'T', ?, ?, ?, (SELECT branchcode FROM branches LIMIT 1), (SELECT categorycode FROM categories LIMIT 1))},
        undef, "Perm_$userid", "c$userid", $userid, $args{flags} // 0
    );
    my $number = $dbh->{mysql_insertid};
    $dbh->do( q{INSERT INTO user_permissions (borrowernumber, module_bit, code) VALUES (?, ?, ?)}, undef, $number, $bit, $_ )
        for @{ $args{perms} || [] };
    return { number => $number, id => $userid, flags => $args{flags} // 0 };
}

# --- install / upgrade / uninstall ---------------------------------------------------
$dbh->do( q{DELETE FROM permissions WHERE module_bit = ? AND code = ?}, undef, $bit, $code );
$plugin->store_data( { owned_permissions => q{} } );

ok( $plugin->_add_permissions, 'adding the permissions succeeds' );
is( permission_count(), 1, 'the permission is added to the plugins flag' );
is( $plugin->retrieve_data('owned_permissions'), $code, 'and recorded as created by the plugin' );
$plugin->_add_permissions;
is( permission_count(), 1, 'adding again does not duplicate it' );

# --- who can read and who can write -----------------------------------------------------
my $super    = make_staff( 'perm_super',    flags => 1 );
my $admin    = make_staff( 'perm_admin',    perms => ['admin'] );
my $editor   = make_staff( 'perm_editor',   perms => [ 'admin', $code ] );
my $edit_only = make_staff( 'perm_editonly', perms => [$code] );
my $nobody   = make_staff('perm_nobody');
my $whole    = make_staff( 'perm_whole', flags => 1 << $bit );

ok( $access->can_read($super)   && $access->can_write($super),   'a superlibrarian can read and write' );
ok( $access->can_read($whole)   && $access->can_write($whole),   'the whole plugins permission can read and write' );
ok( $access->can_read($admin)   && !$access->can_write($admin),  'plugins_admin alone can read but not write' );
ok( $access->can_read($editor)  && $access->can_write($editor),  'plugins_admin plus crontab_edit can read and write' );
ok( !$access->can_read($edit_only) && !$access->can_write($edit_only), 'crontab_edit without plugins_admin can do neither' );
ok( !$access->can_read($nobody) && !$access->can_write($nobody), 'staff with neither can do neither' );
ok( !$access->can_read(undef)   && !$access->can_write( {} ),    'no user environment means no access' );

my @holders = $access->permission_holders;
my %via = map { $_->{name} => $_->{via} } @holders;
is( $via{'T Perm_perm_super'},  'superlibrarian', 'superlibrarians are listed' );
is( $via{'T Perm_perm_whole'},  'plugins',        'holders of the whole plugins permission are listed' );
is( $via{'T Perm_perm_editor'}, $code,            'holders of crontab_edit are listed' );
ok( !exists $via{'T Perm_perm_admin'}, 'read-only staff are not listed' );

# --- every REST action checks access, and the write ones need write --------------
{
    my %level;
    for my $file (qw(Jobs Backups Scripts)) {
        my $path = "$Bin/../Koha/Plugin/Com/OpenFifth/Crontab/REST/V1/Cron/$file.pm";
        open my $fh, '<', $path or die "$path: $!";
        my $text = do { local $/; <$fh> };
        while ( $text =~ /^sub (\w+) \{\n(.*?)(?=^sub |\z)/msg ) {
            my ( $name, $body ) = ( $1, $2 );
            next if $name =~ /^_/;
            $level{"${file}::$name"} = $body =~ /Access->check\(\$c, q\{(read|write)\}\)/ ? $1 : 'none';
        }
    }
    my @unchecked = grep { $level{$_} eq 'none' } sort keys %level;
    is_deeply( \@unchecked, [], 'every REST action checks access' );

    my @writes = sort grep { $level{$_} eq 'write' } keys %level;
    is_deeply(
        \@writes,
        [ sort qw(Jobs::add Jobs::migrate Jobs::update Jobs::delete Jobs::enable Jobs::disable Backups::restore) ],
        'exactly the actions that change the crontab need write access'
    );
}

# --- migrating the old user allowlist ------------------------------------------------------
{
    my $member  = make_staff( 'perm_listed', perms => ['admin'] );
    my $other   = make_staff( 'perm_other',  perms => ['admin'] );

    $plugin->store_data( { user_allowlist => $member->{number}, permissions_migrated => undef } );
    $plugin->_migrate_user_allowlist;
    ok( $access->can_write($member), 'a user on the allowlist gets crontab_edit' );
    ok( !$access->can_write($other), '...and another plugins_admin holder does not' );
    is( $plugin->retrieve_data('user_allowlist'), undef, 'the allowlist is cleared' );

    # an empty allowlist meant every plugins_admin holder could write
    $plugin->store_data( { user_allowlist => q{}, permissions_migrated => undef } );
    $plugin->_migrate_user_allowlist;
    ok( $access->can_write($other), 'with no allowlist, plugins_admin holders keep what they could do' );
    ok( !$access->can_write($edit_only), '...but crontab_edit alone still does not give access' );

    # runs once
    my $late = make_staff( 'perm_late', perms => ['admin'] );
    $plugin->_migrate_user_allowlist;
    ok( !$access->can_write($late), 'the migration does not run a second time' );
}

# an allowlist with nothing usable in it grants nobody, rather than falling back
{
    my $victim = make_staff( 'perm_victim', perms => ['admin'] );
    $plugin->store_data( { user_allowlist => 'abc, ;', permissions_migrated => undef } );
    $plugin->_migrate_user_allowlist;
    ok( !$access->can_write($victim), 'an allowlist of unusable entries does not grant every plugins_admin holder' );
}

# a fresh install has nothing to migrate, so a later upgrade must not grant anyone
{
    my $newcomer = make_staff( 'perm_newcomer', perms => ['admin'] );
    $plugin->store_data( { user_allowlist => undef, permissions_migrated => undef } );
    {
        no warnings 'redefine';
        local *Koha::Plugin::Com::OpenFifth::Crontab::_add_permissions = sub { 1 };
        local $SIG{__WARN__} = sub { };
        eval { $plugin->install };
    }
    is( $plugin->retrieve_data('permissions_migrated'), 1, 'install marks the migration as done' );
    $plugin->_migrate_user_allowlist;
    ok( !$access->can_write($newcomer), 'a later upgrade of a fresh install grants nobody' );
}

# --- uninstall ---------------------------------------------------------------------------------
$plugin->_remove_permissions;
is( permission_count(), 1, 'uninstall keeps a permission staff still hold' );
$dbh->do( q{DELETE FROM user_permissions WHERE module_bit = ? AND code = ?}, undef, $bit, $code );
$plugin->_remove_permissions;
is( permission_count(), 0, 'uninstall removes a permission nobody holds' );

$dbh->do( q{INSERT INTO permissions (module_bit, code, description) VALUES (?, ?, 'created elsewhere')}, undef, $bit, $code );
$plugin->store_data( { owned_permissions => q{} } );
$plugin->_add_permissions;
is( $plugin->retrieve_data('owned_permissions'), q{}, 'a pre-existing permission is not recorded as ours' );
$plugin->_remove_permissions;
is( permission_count(), 1, 'uninstall leaves a permission the plugin did not create' );

$schema->storage->txn_rollback;
done_testing();
