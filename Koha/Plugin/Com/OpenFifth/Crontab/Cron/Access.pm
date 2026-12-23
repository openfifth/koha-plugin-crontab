# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Copyright 2023-2026 Open Fifth and contributors
#
# This program is free software: you can redistribute it and/or modify it
# under the terms of the GNU Affero General Public License as published by
# the Free Software Foundation, either version 3 of the License, or (at your
# option) any later version.
#
# This program is distributed in the hope that it will be useful, but WITHOUT
# ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
# FITNESS FOR A PARTICULAR PURPOSE. See the GNU Affero General Public License
# for more details.
#
# You should have received a copy of the GNU Affero General Public License
# along with this program. If not, see <https://www.gnu.org/licenses/>.

use utf8;

package Koha::Plugin::Com::OpenFifth::Crontab::Cron::Access;

use Modern::Perl;

use C4::Auth ();
use C4::Context;

=head1 NAME

Koha::Plugin::Com::OpenFifth::Crontab::Cron::Access - who may read and change the crontab

=head1 DESCRIPTION

Two levels, both Koha staff permissions rather than a list kept by the plugin:

=over

=item read

Koha's own C<plugins_admin> permission, which is also what C<plugins/run.pl>
requires to open the plugin's C<admin> page. Lets a user see jobs, scripts,
system entries and crontab versions.

=item write

The plugin's own C<plugins_crontab_edit> permission (see C<@PERMISSIONS> in
the plugin module) on top of read. Lets a user add, change, migrate, enable,
disable and delete jobs and restore a version.

=back

Superlibrarians have both. Every REST action and the C<admin> page go through
here; a new endpoint must call C<check> first.

=cut

our $READ_PERMISSION  = 'admin';
our $WRITE_PERMISSION = 'crontab_edit';

=head2 can_read

    my $ok = Access->can_read($userenv);

=cut

sub can_read {
    my ( $class, $userenv ) = @_;
    return $class->_has( $userenv, $READ_PERMISSION );
}

=head2 can_write

Write access also needs read access: someone holding only C<crontab_edit>
cannot open the page or the API.

=cut

sub can_write {
    my ( $class, $userenv ) = @_;
    return $class->can_read($userenv) && $class->_has( $userenv, $WRITE_PERMISSION );
}

sub _has {
    my ( $class, $userenv, $code ) = @_;

    return 0 unless $userenv && $userenv->{number};
    return 1 if $userenv->{flags} && $userenv->{flags} == 1;    # superlibrarian
    return 0 unless defined $userenv->{id} && length $userenv->{id};

    return C4::Auth::haspermission( $userenv->{id}, { plugins => $code } ) ? 1 : 0;
}

=head2 check

    if ( my $r = Access->check( $c, 'write' ) ) { return $r; }

Returns undef when the current user may do what C<$level> ('read' or 'write')
needs, otherwise renders a 401 (not logged in) or 403 (not permitted) response
and returns it.

=cut

sub check {
    my ( $class, $c, $level ) = @_;

    my $userenv = C4::Context->userenv;
    unless ( $userenv && $userenv->{number} ) {
        return $c->render( status => 401, openapi => { error => "Authentication required" } );
    }

    if ( $level eq 'write' ) {
        return if $class->can_write($userenv);
        return $c->render(
            status  => 403,
            openapi => { error => "You do not have permission to change the crontab" }
        );
    }

    return if $class->can_read($userenv);
    return $c->render( status => 403, openapi => { error => "You are not authorised to use this plugin" } );
}

=head2 permission_holders

Staff who can change the crontab, for the Configure page: superlibrarians,
holders of the whole Koha C<plugins> permission, and those granted
C<plugins_crontab_edit> (who also need C<plugins_admin> to use it).

Returns a list of C<< { borrowernumber, name, via } >> hashes, where C<via> is
C<superlibrarian>, C<plugins> or C<crontab_edit>. Only what the Configure page
needs is returned.

=cut

sub permission_holders {
    my ($class) = @_;

    my $dbh = C4::Context->dbh;
    my %by_borrower;

    my $flag_bit = sub {
        my ($flag) = @_;
        return ( $dbh->selectrow_array( q{SELECT bit FROM userflags WHERE flag = ?}, undef, $flag ) )[0];
    };

    my $add = sub {
        my ( $rows, $via ) = @_;
        for my $row (@$rows) {
            $by_borrower{ $row->{borrowernumber} } //= {
                borrowernumber => $row->{borrowernumber},
                name           => join( ' ', grep { defined && length } $row->{firstname}, $row->{surname} ),
                via            => $via,
            };
        }
    };

    my $select = q{SELECT borrowernumber, firstname, surname FROM borrowers};

    my $super   = $flag_bit->('superlibrarian');
    my $plugins = $flag_bit->('plugins');

    $add->( $dbh->selectall_arrayref( "$select WHERE flags & ( 1 << ? )", { Slice => {} }, $super ), 'superlibrarian' )
        if defined $super;
    $add->( $dbh->selectall_arrayref( "$select WHERE flags & ( 1 << ? )", { Slice => {} }, $plugins ), 'plugins' )
        if defined $plugins;
    $add->(
        $dbh->selectall_arrayref(
            q{
                SELECT b.borrowernumber, b.firstname, b.surname
                FROM user_permissions up
                JOIN userflags f ON f.bit = up.module_bit AND f.flag = 'plugins'
                JOIN borrowers b USING (borrowernumber)
                WHERE up.code = ?
            }, { Slice => {} }, $WRITE_PERMISSION
        ),
        $WRITE_PERMISSION
    );

    return sort { lc( $a->{name} ) cmp lc( $b->{name} ) } values %by_borrower;
}

1;
