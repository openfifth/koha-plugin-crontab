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

package Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job;

# Job management operations

use Modern::Perl;
use POSIX qw(strftime);
use UUID;
use Koha::Plugin::Com::OpenFifth::Crontab::Cron::VendorLib;
use Config::Crontab;
use Scalar::Util qw(refaddr);

=head1 NAME

Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job - Job management operations

=head1 SYNOPSIS

    my $job = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new({
        crontab => $crontab_instance,
    });

    my $jobs = $job->get_plugin_managed_jobs();
    my $block = $job->create_job_block({ ... });

=head1 DESCRIPTION

This module handles all job-related operations including creation, parsing,
listing, and modification of cron jobs.

=head1 METHODS

=cut

=head2 new

Constructor

    my $job = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new({
        crontab => $crontab_instance,  # Required: Crontab model instance
    });

=cut

sub new {
    my ( $class, $args ) = @_;

    die "crontab instance required" unless $args->{crontab};

    my $self = {
        crontab => $args->{crontab},
    };

    bless $self, $class;

    return $self;
}

=head2 escape_percent / unescape_percent / event_command

In a crontab line an unescaped C<%> is not part of the command: cron turns the
first one into a newline and feeds everything after it to the command as
standard input. A command that really contains C<%> (C<date +%F>) is
therefore written with each C<%> as C<\%>. The plugin does that on write
(C<escape_percent>) and undoes it on read (C<unescape_percent>), so
everything above the file works with the plain text. C<event_command> is the
logical command of a C<Config::Crontab::Event>.

    my $text = $job->event_command($event);

=cut

sub escape_percent   { my ( $self, $text ) = @_; $text =~ s/%/\\%/g;  return $text }
sub unescape_percent { my ( $self, $text ) = @_; $text =~ s/\\%/%/g; return $text }
sub event_command    { my ( $self, $event ) = @_; return $self->unescape_percent( $event->command ) }

=head2 normalize_command

A command as a client sent it: trimmed, with a cron-style C<\%> taken as a
plain C<%>. Clients (and the old parameter builder) wrote the cron escape
themselves; to the shell C<\%> is the same plain C<%>, so it is accepted
rather than refused, and the line written is the same as before.

    my $command = $job->normalize_command($text);

=cut

sub normalize_command {
    my ( $self, $command ) = @_;
    return $command unless defined $command && !ref $command;
    $command =~ s/^\s+|\s+$//g;
    $command =~ s/\\%/%/g;
    return $command;
}

=head2 parse_job_metadata

Parse metadata from comment block above a cron entry

    my $metadata = $job->parse_job_metadata($block);

Returns hashref with metadata, or undef if not a plugin-managed job

=cut

sub parse_job_metadata {
    my ( $self, $block ) = @_;

    my %metadata;

    # Config::Crontab reads a comment line containing "=" (for example
    # "# @name: Nightly a=b report" or "# @description: --lost 30=1") as a
    # commented-out environment assignment, not a comment. Its dump gives the
    # line back (minus the space after the '#'), so the metadata is recovered
    # from those too; without that a job name or description containing "="
    # silently reads back empty and is lost the next time the job is saved.
    my @comments = map { $_->data() } $block->select( -type => 'comment' );
    push @comments, map { my $line = $_->dump(); chomp $line; $line } grep { !$_->active } $block->select( -type => 'env' );

    for my $data (@comments) {

        # Parse structured metadata (@key: value format)
        if ( $data =~ /^\s*#\s*\@(\w+(?:-\w+)*):\s*(.+)\s*$/ ) {
            my ( $key, $value ) = ( $1, $2 );
            $metadata{$key} = $value;
        }
    }

    # Only consider this job manageable if it has our ID marker
    return unless $metadata{'crontab-manager-id'};

    return \%metadata;
}

=head2 validate_job_fields

Validate the user-supplied free-text fields of a job (name, description,
schedule, command, environment) before they are written to the crontab.

The crontab is a line-oriented file, so a newline in any value written
into it -- a comment (name/description), an environment variable, the
schedule or the command -- would start a new, attacker-controlled crontab
line, running arbitrary commands regardless of the script allowlist. Every
field is therefore required to be single-line, and environment variable
names must be plain identifiers.

    my $check = $job->validate_job_fields($data);

This checks the shape of the data only. Whether a job may set environment
variables at all is a separate rule: see C<check_environment_change>.

Only fields present in C<$data> are checked. Returns
C<< { valid => 1 } >> or C<< { valid => 0, error => '...' } >>.

=cut

sub validate_job_fields {
    my ( $self, $data ) = @_;

    my %limits = ( name => 255, description => 2000, schedule => 255, command => 4096 );
    for my $field (qw(name description schedule command)) {
        next unless defined $data->{$field};
        my $value = $data->{$field};
        return { valid => 0, error => "Field '$field' must be a single line of text" }
            if ref $value || $value =~ /[\r\n\0]/;
        return { valid => 0, error => "Field '$field' is too long (maximum $limits{$field} characters)" }
            if length $value > $limits{$field};
        return { valid => 0, error => "Field '$field' must not escape a percent sign (write '%', not '\\%'): the plugin escapes it for cron itself" }
            if $field eq 'command' && $value =~ /\\%/;
    }

    if ( defined $data->{environment} ) {
        return { valid => 0, error => "Field 'environment' must be an object of NAME => value pairs" }
            unless ref $data->{environment} eq 'HASH';

        for my $name ( sort keys %{ $data->{environment} } ) {
            my $value = $data->{environment}{$name};
            return { valid => 0, error => "Invalid environment variable name '" . ( $name =~ s/[^\x20-\x7e]/?/gr ) . "' (letters, digits and underscores only, not starting with a digit)" }
                unless $name =~ /^[A-Za-z_][A-Za-z0-9_]*$/;
            return { valid => 0, error => "Environment variable '$name' must have a single-line text value" }
                if !defined $value || ref $value || $value =~ /[\r\n\0]/;
        }
    }

    return { valid => 1 };
}

=head2 check_environment_change

Jobs cannot set environment variables. In a crontab an environment line is
not scoped to the job beside it: it stays in effect for every entry that
follows it in the file -- managed by this plugin or not -- until it is set
again, so a "job-level" variable is really a change to every later job
(a C<MAILTO> that redirects other jobs' output, a C<KOHA_CRON_PATH> that
makes an approved script name resolve to a different file, C<PERL5OPT>
loading arbitrary code). Variables belong in the crontab header, which the
plugin shows read-only.

    my $check = $job->check_environment_change( $requested, $existing );

C<$requested> is the environment submitted with an add or update;
C<$existing> is what the job already has (none, for a new job). The
request is acceptable if it adds and changes nothing: absent, empty, or a
subset of C<$existing> with the same values. That lets a job that already
carries variables be edited, and have them removed, without being able to
set new ones.

Returns C<< { valid => 1 } >> or C<< { valid => 0, error => '...' } >>.

=cut

sub check_environment_change {
    my ( $self, $requested, $existing ) = @_;

    return { valid => 1 } unless defined $requested;
    return { valid => 0, error => "Field 'environment' must be an object of NAME => value pairs" }
        unless ref $requested eq 'HASH';

    $existing = {} unless ref $existing eq 'HASH';
    my $trim = sub { my $v = shift // ''; $v =~ s/^\s+|\s+$//g; $v };

    for my $name ( sort keys %$requested ) {
        next if exists $existing->{$name} && $trim->( $existing->{$name} ) eq $trim->( $requested->{$name} );

        return {
            valid => 0,
            error => "Job-level environment variables are not supported ('"
                . ( $name =~ s/[^\x20-\x7e]/?/gr )
                . "'): in a crontab they stay in effect for every later entry, not just this job. "
                . "Set variables in the crontab header instead.",
        };
    }

    return { valid => 1 };
}

=head2 create_job_block

Create a crontab block with metadata for a job

    my $block = $job->create_job_block({
        id => $uuid,
        name => 'Job Name',
        description => 'Job description',
        schedule => '0 2 * * *',
        command => '/path/to/command',
        environment => { VAR1 => 'value1' }, # optional
        created => '2025-10-15 10:00:00',    # optional, defaults to now
        updated => '2025-10-15 10:00:00',    # optional, defaults to now
    });

=cut

sub create_job_block {
    my ( $self, $job_data ) = @_;

    # Last line of defence: whatever the caller validated, never write a
    # value containing a newline (or an invalid variable name) into the
    # crontab -- it would become a new crontab line.
    my $safe = $self->validate_job_fields($job_data);
    die "Refusing to write unsafe job data: $safe->{error}\n" unless $safe->{valid};

    my $now = strftime( "%Y-%m-%d %H:%M:%S", localtime );

    my $block = Config::Crontab::Block->new();
    my @lines;

    # Add metadata as comments
    push @lines,
      Config::Crontab::Comment->new(
        -data => "# \@crontab-manager-id: " . $job_data->{id} );

    push @lines,
      Config::Crontab::Comment->new( -data => "# \@name: " . $job_data->{name} )
      if $job_data->{name};

    push @lines,
      Config::Crontab::Comment->new(
        -data => "# \@description: " . $job_data->{description} )
      if $job_data->{description};

    push @lines,
      Config::Crontab::Comment->new(
        -data => "# \@created: " . ( $job_data->{created} || $now ) );

    push @lines,
      Config::Crontab::Comment->new(
        -data => "# \@updated: " . ( $job_data->{updated} || $now ) );

    push @lines,
      Config::Crontab::Comment->new(
        -data => "# \@managed-by: koha-crontab-plugin" );

    # Add environment variables if present
    if ( $job_data->{environment} && ref( $job_data->{environment} ) eq 'HASH' )
    {
        for my $key ( sort keys %{ $job_data->{environment} } ) {
            my $value = $job_data->{environment}->{$key};
            push @lines,
              Config::Crontab::Env->new(
                -name  => $key,
                -value => $value
              );
        }
    }

    # Add the cron entry with active flag based on enabled status
    my $event = Config::Crontab::Event->new(
        -datetime => $job_data->{schedule},
        -command  => $self->escape_percent( $job_data->{command} )
    );

    # Set active flag (1 = enabled/uncommented, 0 = disabled/commented)
    my $enabled = defined $job_data->{enabled} ? $job_data->{enabled} : 1;
    $event->active($enabled);

    push @lines, $event;

    $block->lines( \@lines );

    return $block;
}

=head2 block_environment

The environment variables a job block really sets, as a hashref of name =>
value. Only active assignments count: a commented-out one (C<#NAME=value>) is
not a variable, and Config::Crontab also reports a metadata comment that
contains "=" as one (see C<parse_job_metadata>).

    my $env = $job->block_environment($block);

=cut

sub block_environment {
    my ( $self, $block ) = @_;

    my %environment;
    for my $env ( $block->select( -type => 'env' ) ) {
        next unless $env->active;
        $environment{ $env->name } = $env->value;
    }

    return \%environment;
}

=head2 get_plugin_managed_jobs

Get all jobs managed by this plugin from the crontab, or from a given
C<Config::Crontab> object (for example a backup to be restored)

    my $jobs = $job->get_plugin_managed_jobs();
    my $jobs = $job->get_plugin_managed_jobs($candidate_ct);

Returns an arrayref of hashrefs containing job data

=cut

sub get_plugin_managed_jobs {
    my ( $self, $ct ) = @_;

    $ct ||= $self->{crontab}->read();
    return [] unless $ct;

    my @jobs;

    for my $block ( $ct->blocks ) {
        my $metadata = $self->parse_job_metadata($block);
        next unless $metadata;
        next
          unless $metadata->{'managed-by'}
          && $metadata->{'managed-by'} eq 'koha-crontab-plugin';

        # Extract the cron event from the block
        my @events = $block->select( -type => 'event' );
        next unless @events;

        my $event = $events[0];    # Take first event in block

        # Extract environment variables
        my %environment = %{ $self->block_environment($block) };

        my $job = {
            id          => $metadata->{'crontab-manager-id'},
            name        => $metadata->{name}        || '',
            description => $metadata->{description} || '',
            schedule    => $event->datetime,
            command     => $self->event_command($event),
            environment => \%environment,
            created     => $metadata->{created} || '',
            updated     => $metadata->{updated} || '',
            enabled     => $event->active
            ? 1
            : 0,    # Check active flag (1 = uncommented, 0 = commented)
        };

        push @jobs, $job;
    }

    return \@jobs;
}

=head2 get_all_crontab_entries

Get ALL entries from the crontab (plugin-managed + system)

Returns an arrayref of hashrefs with job data and a 'managed' flag

=cut

sub get_all_crontab_entries {
    my ( $self, $ct ) = @_;

    $ct ||= $self->{crontab}->read();
    return [] unless $ct;

    my @entries;

    for my $block ( $ct->blocks ) {
        my $metadata = $self->parse_job_metadata($block);
        my $is_managed =
             $metadata
          && $metadata->{'managed-by'}
          && $metadata->{'managed-by'} eq 'koha-crontab-plugin';

        # Extract ALL cron events from the block
        my @events = $block->select( -type => 'event' );
        next unless @events;

        # Get any comments for system entries (shared across all events in block)
        my @comments     = $block->select( -type => 'comment' );
        my @comment_text = map { $_->data } @comments;

        # Iterate through ALL events in the block
        for my $event (@events) {
            my $entry = {
                schedule => $event->datetime,
                command  => $self->event_command($event),
                managed  => $is_managed    ? 1 : 0,
                enabled  => $event->active ? 1 : 0,
                comments => \@comment_text,
            };

            # Add metadata if plugin-managed
            if ($is_managed) {
                $entry->{id}          = $metadata->{'crontab-manager-id'};
                $entry->{name}        = $metadata->{name}        || '';
                $entry->{description} = $metadata->{description} || '';
                $entry->{created}     = $metadata->{created}     || '';
                $entry->{updated}     = $metadata->{updated}     || '';
            }

            push @entries, $entry;
        }
    }

    return \@entries;
}

=head2 get_global_environment

Get global environment variables from the crontab

Returns a hashref of environment variable name => value pairs

=cut

sub get_global_environment {
    my ($self) = @_;

    my $ct = $self->{crontab}->read();
    return {} unless $ct;

    my %env;

    # Get global environment variables (not inside blocks)
    my @lines = $ct->select( -type => 'env' );
    for my $line (@lines) {
        next unless $line && ref($line);
        $env{ $line->name } = $line->value;
    }

    return \%env;
}

=head2 generate_job_id

Generate a unique UUID for a job

    my $uuid = $job->generate_job_id();

=cut

sub generate_job_id {
    my ($self) = @_;

    my $uuid;
    UUID::generate($uuid);

    my $uuid_string;
    UUID::unparse($uuid, $uuid_string);

    return $uuid_string;
}

=head2 find_job_block

Find a job block by ID

    my $block = $job->find_job_block($ct, $job_id);

Returns the block if found, undef otherwise

=cut

sub find_job_block {
    my ( $self, $ct, $job_id ) = @_;

    for my $block ( $ct->blocks ) {
        my $metadata = $self->parse_job_metadata($block);
        next unless $metadata;

        if ( $metadata->{'crontab-manager-id'} eq $job_id ) {
            return $block;
        }
    }

    return;
}

=head2 update_job_block

Update an existing job block with new data

    my $success = $job->update_job_block($block, {
        name => 'New Name',
        description => 'New description',
        schedule => '0 3 * * *',
        command => '/new/command',
    });

=cut

sub update_job_block {
    my ( $self, $block, $updates ) = @_;

    # Get existing metadata
    my $metadata = $self->parse_job_metadata($block);
    return 0 unless $metadata;

    my @existing_events  = $block->select( -type => 'event' );
    my $existing_enabled = @existing_events ? $existing_events[0]->active : 1;

    # Create updated block
    my $job_data = {
        id          => $metadata->{'crontab-manager-id'},
        name        => $updates->{name}        // $metadata->{name},
        description => $updates->{description} // $metadata->{description},
        schedule    => $updates->{schedule}    // '',
        command     => $updates->{command}     // '',
        environment => $updates->{environment},
        created     => $metadata->{created},
        updated     => strftime( "%Y-%m-%d %H:%M:%S", localtime ),
        enabled     => $updates->{enabled}     // $existing_enabled,
    };

    # If schedule/command not provided in updates, extract from existing block
    unless ( $job_data->{schedule} ) {
        my @events = $block->select( -type => 'event' );
        $job_data->{schedule} = $events[0]->datetime if @events;
    }

    unless ( $job_data->{command} ) {
        my @events = $block->select( -type => 'event' );
        $job_data->{command} = $self->event_command( $events[0] ) if @events;
    }

    # Get existing environment if not provided
    unless ( $job_data->{environment} ) {
        my %env = %{ $self->block_environment($block) };
        $job_data->{environment} = \%env if %env;
    }

    # Create new block
    my $new_block = $self->create_job_block($job_data);

    # Replace lines in the existing block
    $block->lines( [ $new_block->lines ] );

    return 1;
}

=head2 find_unmanaged_entry

Find an unmanaged (non-plugin) block/event pair matching the given
schedule, command, and comments exactly.

    my ( $block, $event ) = $job->find_unmanaged_entry( $ct, $schedule, $command, $comments );

$comments is an arrayref of raw comment line strings, in the same order
$block->select(-type => 'comment') returns them (i.e. as returned by
get_all_crontab_entries's 'comments' field for this entry).

Returns ($block, $event) if found, or an empty list if not. Never matches a
block that's already plugin-managed.

=cut

sub find_unmanaged_entry {
    my ( $self, $ct, $schedule, $command, $comments ) = @_;

    $comments ||= [];

    for my $block ( $ct->blocks ) {
        my $metadata = $self->parse_job_metadata($block);
        my $is_managed =
             $metadata
          && $metadata->{'managed-by'}
          && $metadata->{'managed-by'} eq 'koha-crontab-plugin';
        next if $is_managed;

        my @block_comments = map { $_->data } $block->select( -type => 'comment' );
        next unless _comments_match( \@block_comments, $comments );

        for my $event ( $block->select( -type => 'event' ) ) {
            next unless $event->datetime eq $schedule && $self->event_command($event) eq $command;
            return ( $block, $event );
        }
    }

    return ();
}

=head2 entry_matches

Check whether a get_all_crontab_entries()-shaped entry matches the given
schedule, command, and comments exactly.

    my $matches = $job->entry_matches( $entry, $schedule, $command, $comments );

=cut

sub entry_matches {
    my ( $self, $entry, $schedule, $command, $comments ) = @_;

    return 0 unless $entry->{schedule} eq $schedule && $entry->{command} eq $command;
    return _comments_match( $entry->{comments} || [], $comments || [] );
}

=head2 extract_event_from_block

Remove a single event from a block, preserving any sibling events and the
block's own comments. If the event is the block's only event, the entire
block is removed from the crontab instead.

    $job->extract_event_from_block( $ct, $block, $event );

=cut

sub extract_event_from_block {
    my ( $self, $ct, $block, $event ) = @_;

    my @events = $block->select( -type => 'event' );

    if ( scalar(@events) <= 1 ) {
        $ct->remove($block);
        return;
    }

    my $target_addr      = refaddr($event);
    my @remaining_lines = grep { refaddr($_) != $target_addr } $block->lines;
    $block->lines( \@remaining_lines );

    return;
}

=head2 _comments_match

Compare two arrayrefs of raw comment line strings for exact equality
(same length, same strings, same order).

=cut

sub _comments_match {
    my ( $a, $b ) = @_;

    return 0 unless scalar(@$a) == scalar(@$b);
    for my $i ( 0 .. $#$a ) {
        return 0 unless $a->[$i] eq $b->[$i];
    }
    return 1;
}

1;

=head1 AUTHOR

Martin Renvoize <martin.renvoize@openfifth.co.uk>

=head1 COPYRIGHT

Copyright 2025 Open Fifth

=head1 LICENSE

Copyright 2023-2026 Open Fifth and contributors

This program is free software: you can redistribute it and/or modify it under
the terms of the GNU Affero General Public License as published by the Free
Software Foundation, either version 3 of the License, or (at your option) any
later version. See the F<LICENSE> file for the full text.

=cut
