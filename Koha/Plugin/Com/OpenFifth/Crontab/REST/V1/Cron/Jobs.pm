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

package Koha::Plugin::Com::OpenFifth::Crontab::REST::V1::Cron::Jobs;

use Modern::Perl;
use Mojo::Base 'Mojolicious::Controller';

use C4::Context;
use C4::Log qw( logaction );
use Koha::Plugin::Com::OpenFifth::Crontab;
use Koha::Plugin::Com::OpenFifth::Crontab::Cron::File;
use Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job;
use Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script;
use POSIX qw(strftime);
use Try::Tiny;

=head1 NAME

Koha::Plugin::Com::OpenFifth::Crontab::REST::V1::Cron::Jobs

=head1 API

=head2 Class Methods

=head3 list

List all cron jobs

=cut

sub list {
    my $c = shift->openapi->valid_input or return;

    if ( my $r = _check_user_allowlist($c) ) { return $r; }

    try {
        my $plugin  = Koha::Plugin::Com::OpenFifth::Crontab->new( {} );
        my $crontab = Koha::Plugin::Com::OpenFifth::Crontab::Cron::File->new(
            { plugin => $plugin, }
        );
        my $job_model = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new(
            { crontab => $crontab }
        );
        my $script_model = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script->new(
            { crontab => $crontab }
        );

        my $jobs        = $job_model->get_plugin_managed_jobs();
        my $all_entries = $job_model->get_all_crontab_entries();

        my @jobs_data = map {
            my $job = $_;

            my %violations;
            $violations{steps_mismatch} = 1 if $job->{chain_error};
            for my $step ( $job->{chain_error} ? () : @{ $job->{steps} } ) {
                my $lookup = $script_model->validate_command($step);
                next unless $lookup->{valid} && $lookup->{policy};
                my $policy = $lookup->{policy};

                if ( $policy->{non_repeatable} ) {
                    my $check = $script_model->check_non_repeatable( $lookup->{script}, $all_entries, $job->{id} );
                    $violations{non_repeatable} = 1 unless $check->{valid};
                }

                if ( $policy->{allowed_hours} ) {
                    my $check = $script_model->check_allowed_hours( $policy->{allowed_hours}, $job->{schedule} );
                    $violations{allowed_hours} = 1 unless $check->{valid};
                }
            }
            my @violations = sort keys %violations;

            {
                id                => $job->{id},
                name              => $job->{name},
                description       => $job->{description},
                schedule          => $job->{schedule},
                command           => $job->{command},
                steps             => $job->{steps},
                enabled           => $job->{enabled} ? Mojo::JSON->true : Mojo::JSON->false,
                environment       => $job->{environment},
                created_at        => $job->{created},
                updated_at        => $job->{updated},
                policy_violations => \@violations,
            };
        } @$jobs;

        return $c->render(
            status  => 200,
            openapi => { jobs => \@jobs_data }
        );
    }
    catch {
        return $c->render(
            status  => 500,
            openapi => { error => "Failed to fetch jobs: $_" }
        );
    };
}

=head3 get

Get a specific cron job

=cut

sub get {
    my $c = shift->openapi->valid_input or return;

    if ( my $r = _check_user_allowlist($c) ) { return $r; }

    my $job_id = $c->validation->param('job_id');

    try {
        my $plugin  = Koha::Plugin::Com::OpenFifth::Crontab->new( {} );
        my $crontab = Koha::Plugin::Com::OpenFifth::Crontab::Cron::File->new(
            { plugin => $plugin, }
        );
        my $job_model = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new(
            { crontab => $crontab }
        );

        my $jobs = $job_model->get_plugin_managed_jobs();
        my ($job) = grep { $_->{id} eq $job_id } @$jobs;

        unless ($job) {
            return $c->render(
                status  => 404,
                openapi => { error => "Job not found" }
            );
        }

        return $c->render(
            status  => 200,
            openapi => {
                id          => $job->{id},
                name        => $job->{name},
                description => $job->{description},
                schedule    => $job->{schedule},
                command     => $job->{command},
                steps       => $job->{steps},
                enabled     => $job->{enabled}
                ? Mojo::JSON->true
                : Mojo::JSON->false,
                environment => $job->{environment},
                created_at  => $job->{created},
                updated_at  => $job->{updated}
            }
        );
    }
    catch {
        return $c->render(
            status  => 500,
            openapi => { error => "Failed to fetch job: $_" }
        );
    };
}

=head3 add

Create a new cron job

=cut

sub add {
    my $c = shift->openapi->valid_input or return;

    if ( my $r = _check_user_allowlist($c) ) { return $r; }

    my $plugin  = Koha::Plugin::Com::OpenFifth::Crontab->new( {} );
    my $logging = $plugin->retrieve_data('enable_logging') // 1;

    my $body = $c->req->json;

    # Validate required fields (the commands are 'command', or 'steps' for a chain)
    for my $field (qw/name schedule/) {
        unless ( $body->{$field} ) {
            return $c->render(
                status  => 400,
                openapi => { error => "Missing required field: $field" }
            );
        }
    }
    unless ( $body->{command} || ( ref $body->{steps} eq 'ARRAY' && @{ $body->{steps} } ) ) {
        return $c->render(
            status  => 400,
            openapi => { error => "Missing required field: command" }
        );
    }

    try {
        my $crontab = Koha::Plugin::Com::OpenFifth::Crontab::Cron::File->new(
            { plugin => $plugin, }
        );
        my $job_model = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new(
            { crontab => $crontab }
        );
        my $script_model =
          Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script->new(
            { crontab => $crontab }
          );

        if ( my $err = _fields_error( $job_model, $body ) ) {
            return $c->render( status => 400, openapi => { error => $err } );
        }

        my ( $steps, $steps_error ) = $job_model->request_steps($body);
        return $c->render( status => 400, openapi => { error => $steps_error } ) if $steps_error;

        # Every step must be an approved script and satisfy its policy
        my $validation = $script_model->validate_steps(
            $steps,
            { schedule => $body->{schedule}, entries => $job_model->get_all_crontab_entries() }
        );
        unless ( $validation->{valid} ) {
            return $c->render( status => 400, openapi => { error => $validation->{error} } );
        }

        my $job_id = $job_model->generate_job_id();
        my $now    = strftime( "%Y-%m-%d %H:%M:%S", localtime );

        my $result = $crontab->safely_modify_crontab(
            sub {
                my ($ct) = @_;

                my $block = $job_model->create_job_block(
                    {
                        id          => $job_id,
                        name        => $body->{name},
                        description => $body->{description} || '',
                        schedule    => $body->{schedule},
                        steps       => $steps,
                        enabled     => $body->{enabled},
                        environment => $body->{environment},
                        created     => $now,
                        updated     => $now,
                    }
                );

                $ct->last($block);
                return 1;
            }
        );

        unless ( $result->{success} ) {
            die $result->{error};
        }

        logaction( 'SYSTEMPREFERENCE', 'ADD', $job_id,
            "CrontabPlugin: Created job '" . $body->{name} . "'" )
          if $logging;

        return $c->render(
            status  => 201,
            openapi => {
                id          => $job_id,
                name        => $body->{name},
                description => $body->{description} || '',
                schedule    => $body->{schedule},
                command     => $job_model->render_chain($steps),
                steps       => $steps,
                enabled     => $body->{enabled}
                ? Mojo::JSON->true
                : Mojo::JSON->false,
                environment => $body->{environment} || {},
                created_at  => $now,
                updated_at  => $now
            }
        );
    }
    catch {
        return $c->render(
            status  => 500,
            openapi => { error => "Failed to create job: $_" }
        );
    };
}

=head3 migrate

Migrate an unmanaged (system) crontab entry into a plugin-managed job

=cut

sub migrate {
    my $c = shift->openapi->valid_input or return;

    if ( my $r = _check_user_allowlist($c) ) { return $r; }

    my $plugin  = Koha::Plugin::Com::OpenFifth::Crontab->new( {} );
    my $logging = $plugin->retrieve_data('enable_logging') // 1;

    my $body = $c->req->json;

    for my $field (qw/schedule command/) {
        unless ( $body->{$field} ) {
            return $c->render(
                status  => 400,
                openapi => { error => "Missing required field: $field" }
            );
        }
    }

    my $comments = $body->{comments} || [];

    try {
        my $crontab = Koha::Plugin::Com::OpenFifth::Crontab::Cron::File->new(
            { plugin => $plugin, }
        );
        my $job_model = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new(
            { crontab => $crontab }
        );
        my $script_model =
          Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script->new(
            { crontab => $crontab }
          );

        if ( my $err = _fields_error( $job_model, $body ) ) {
            return $c->render( status => 400, openapi => { error => $err } );
        }

        # A system entry is one command or a chain joined with &&: split it into
        # steps (each must be a permitted script, no other shell syntax), then
        # validate every step exactly as 'add' does
        my ( $pieces, $pieces_error ) = $script_model->chain_steps( $body->{command} );
        return $c->render( status => 400, openapi => { error => $pieces_error } ) unless $pieces;

        my ( $steps, $steps_error ) = $job_model->request_steps( { steps => $pieces } );
        return $c->render( status => 400, openapi => { error => $steps_error } ) if $steps_error;

        # Exclude the entry being migrated from its own duplicate/hours scan
        my @other_entries =
          grep { !$job_model->entry_matches( $_, $body->{schedule}, $body->{command}, $comments ) }
          @{ $job_model->get_all_crontab_entries() };

        my $validation = $script_model->validate_steps(
            $steps,
            { schedule => $body->{schedule}, entries => \@other_entries }
        );
        unless ( $validation->{valid} ) {
            return $c->render( status => 400, openapi => { error => $validation->{error} } );
        }
        my @script_names = map { $_->{script}{name} } @{ $validation->{validations} };
        my $job_name     = join( ' + ', @script_names );
        $job_name = substr( $job_name, 0, 252 ) . '...' if length $job_name > 255;

        my $job_id      = $job_model->generate_job_id();
        my $now         = strftime( "%Y-%m-%d %H:%M:%S", localtime );

        # The description is written back as a single "# @description:" comment
        # line, so the original comment lines must be flattened: a literal
        # newline would turn the continuation into a stray crontab line.
        my $description = join( ' ', grep { length } map { my $line = $_; $line =~ s/^\s*#\s?//; $line =~ s/\s+$//; $line =~ s/[\r\n\0]+/ /g; $line } @$comments );
        $description = substr( $description, 0, 2000 ) if length $description > 2000;
        my $migrated_job;

        my $result = $crontab->safely_modify_crontab(
            sub {
                my ($ct) = @_;

                my ( $block, $event ) =
                  $job_model->find_unmanaged_entry( $ct, $body->{schedule}, $body->{command}, $comments );
                unless ($block) {
                    die "Entry not found";
                }

                my $was_enabled = $event->active ? 1 : 0;

                $job_model->extract_event_from_block( $ct, $block, $event );

                my $new_block = $job_model->create_job_block(
                    {
                        id          => $job_id,
                        name        => $job_name,
                        description => $description,
                        schedule    => $body->{schedule},
                        steps       => $steps,
                        enabled     => $was_enabled,
                        created     => $now,
                        updated     => $now,
                    }
                );

                $ct->last($new_block);

                $migrated_job = {
                    name    => $job_name,
                    enabled => $was_enabled,
                };

                return 1;
            }
        );

        unless ( $result->{success} ) {
            if ( $result->{error} =~ /Entry not found/ ) {
                return $c->render(
                    status  => 404,
                    openapi => { error => "Entry not found" }
                );
            }
            die $result->{error};
        }

        logaction( 'SYSTEMPREFERENCE', 'ADD', $job_id,
            "CrontabPlugin: Migrated system job to managed job '" . $migrated_job->{name} . "'" )
          if $logging;

        return $c->render(
            status  => 201,
            openapi => {
                id          => $job_id,
                name        => $migrated_job->{name},
                description => $description,
                schedule    => $body->{schedule},
                command     => $job_model->render_chain($steps),
                steps       => $steps,
                enabled     => $migrated_job->{enabled}
                ? Mojo::JSON->true
                : Mojo::JSON->false,
                environment => {},
                created_at  => $now,
                updated_at  => $now
            }
        );
    }
    catch {
        return $c->render(
            status  => 500,
            openapi => { error => "Failed to migrate job: $_" }
        );
    };
}

=head3 update

Update an existing cron job

=cut

sub update {
    my $c = shift->openapi->valid_input or return;

    if ( my $r = _check_user_allowlist($c) ) { return $r; }

    my $plugin  = Koha::Plugin::Com::OpenFifth::Crontab->new( {} );
    my $logging = $plugin->retrieve_data('enable_logging') // 1;

    my $job_id = $c->validation->param('job_id');
    my $body   = $c->req->json;

    try {
        my $crontab = Koha::Plugin::Com::OpenFifth::Crontab::Cron::File->new(
            { plugin => $plugin, }
        );
        my $job_model = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new(
            { crontab => $crontab }
        );
        my $script_model =
          Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script->new(
            { crontab => $crontab }
          );

        my $existing_jobs = $job_model->get_plugin_managed_jobs();
        my ($existing_job) = grep { $_->{id} eq $job_id } @$existing_jobs;
        unless ($existing_job) {
            return $c->render(
                status  => 404,
                openapi => { error => "Job not found" }
            );
        }

        if ( my $err = _fields_error( $job_model, $body, $existing_job->{environment} ) ) {
            return $c->render( status => 400, openapi => { error => $err } );
        }

        my ( $steps, $steps_error ) = $job_model->request_steps($body);
        return $c->render( status => 400, openapi => { error => $steps_error } ) if $steps_error;

        # A chain whose recorded steps no longer match the crontab line can't
        # be trusted: it can only be repaired by giving its commands again.
        if ( !$steps && $existing_job->{chain_error} ) {
            return $c->render( status => 400, openapi => { error => $existing_job->{chain_error} } );
        }

        # The commands, and schedule, in effect after this update are held to
        # script policy -- even when only the schedule is changing. When the
        # commands themselves are not being changed this is a soft check: if
        # they can no longer be resolved to approved scripts (the allowlist
        # has tightened since the job was created) policy is simply not
        # enforced rather than blocking an unrelated edit.
        my $validation = $script_model->validate_steps(
            $steps || $existing_job->{steps},
            {
                schedule => $body->{schedule} // $existing_job->{schedule},
                job_id   => $job_id,
                entries  => $job_model->get_all_crontab_entries(),
                soft     => $steps ? 0 : 1,
            }
        );
        unless ( $validation->{valid} ) {
            return $c->render( status => 400, openapi => { error => $validation->{error} } );
        }

        my $updated_job;

        my $result = $crontab->safely_modify_crontab(
            sub {
                my ($ct) = @_;

                my $block = $job_model->find_job_block( $ct, $job_id );
                unless ($block) {
                    die "Job not found";
                }

                # Build updates hash from body
                my %updates;
                $updates{name}        = $body->{name} if defined $body->{name};
                $updates{description} = $body->{description}
                  if defined $body->{description};
                $updates{schedule} = $body->{schedule}
                  if defined $body->{schedule};
                $updates{steps} = $steps if $steps;
                $updates{environment} = $body->{environment}
                  if defined $body->{environment};

                $job_model->update_job_block( $block, \%updates );

                # Get updated job data for response
                my $written = $job_model->job_from_block($block);

                $updated_job = {
                    id          => $written->{id},
                    name        => $written->{name},
                    description => $written->{description},
                    schedule    => $written->{schedule},
                    command     => $written->{command},
                    steps       => $written->{steps},
                    enabled     => $written->{enabled},
                    environment => $written->{environment},
                    created_at  => $written->{created},
                    updated_at  => $written->{updated},
                };

                return 1;
            }
        );

        unless ( $result->{success} ) {
            if ( $result->{error} =~ /Job not found/ ) {
                return $c->render(
                    status  => 404,
                    openapi => { error => "Job not found" }
                );
            }
            die $result->{error};
        }

        logaction( 'SYSTEMPREFERENCE', 'MODIFY', $job_id,
            "CrontabPlugin: Updated job '" . $updated_job->{name} . "'" )
          if $logging;

        return $c->render(
            status  => 200,
            openapi => {
                id          => $updated_job->{id},
                name        => $updated_job->{name},
                description => $updated_job->{description},
                schedule    => $updated_job->{schedule},
                command     => $updated_job->{command},
                steps       => $updated_job->{steps},
                enabled     => $updated_job->{enabled}
                ? Mojo::JSON->true
                : Mojo::JSON->false,
                environment => $updated_job->{environment},
                created_at  => $updated_job->{created_at},
                updated_at  => $updated_job->{updated_at}
            }
        );
    }
    catch {
        return $c->render(
            status  => 500,
            openapi => { error => "Failed to update job: $_" }
        );
    };
}

=head3 delete

Delete a cron job

=cut

sub delete {
    my $c = shift->openapi->valid_input or return;

    if ( my $r = _check_user_allowlist($c) ) { return $r; }

    my $plugin  = Koha::Plugin::Com::OpenFifth::Crontab->new( {} );
    my $logging = $plugin->retrieve_data('enable_logging') // 1;

    my $job_id = $c->validation->param('job_id');

    try {
        my $crontab = Koha::Plugin::Com::OpenFifth::Crontab::Cron::File->new(
            { plugin => $plugin, }
        );
        my $job_model = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new(
            { crontab => $crontab }
        );

        my $job_name;

        my $result = $crontab->safely_modify_crontab(
            sub {
                my ($ct) = @_;

                my $block = $job_model->find_job_block( $ct, $job_id );
                unless ($block) {
                    die "Job not found";
                }

                # Get job name before deletion for logging
                my $metadata = $job_model->parse_job_metadata($block);
                $job_name = $metadata->{name} || '';

                # Remove the block from crontab
                $ct->remove($block);

                return 1;
            }
        );

        unless ( $result->{success} ) {
            if ( $result->{error} =~ /Job not found/ ) {
                return $c->render(
                    status  => 404,
                    openapi => { error => "Job not found" }
                );
            }
            die $result->{error};
        }

        logaction( 'SYSTEMPREFERENCE', 'DELETE', $job_id,
            "CrontabPlugin: Deleted job '$job_name'" )
          if $logging;

        return $c->render(
            status  => 204,
            openapi => { success => Mojo::JSON->true }
        );
    }
    catch {
        return $c->render(
            status  => 500,
            openapi => { error => "Failed to delete job: $_" }
        );
    };
}

=head3 enable

Enable a cron job

=cut

sub enable {
    my $c = shift->openapi->valid_input or return;

    if ( my $r = _check_user_allowlist($c) ) { return $r; }

    my $plugin  = Koha::Plugin::Com::OpenFifth::Crontab->new( {} );
    my $logging = $plugin->retrieve_data('enable_logging') // 1;

    my $job_id = $c->validation->param('job_id');

    try {
        my $crontab = Koha::Plugin::Com::OpenFifth::Crontab::Cron::File->new(
            { plugin => $plugin, }
        );
        my $job_model = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new(
            { crontab => $crontab }
        );

        my $job_name;

        # Enabling a job activates it, so it has to pass everything adding it
        # would: the command must still be an approved script (the allowlist
        # may have tightened, or the job may predate command validation) and
        # the script's declared requirements and policy must still hold. A
        # job that doesn't exist falls through to the 404 below.
        my $script_model = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script->new( { crontab => $crontab } );
        my ($existing_job) = grep { $_->{id} eq $job_id } @{ $job_model->get_plugin_managed_jobs() };
        if ($existing_job) {
            # What cron would run must still be exactly what the recorded
            # steps render to, and every step must pass what adding it would
            if ( $existing_job->{chain_error} ) {
                return $c->render( status => 400, openapi => { error => "Cannot enable job: $existing_job->{chain_error}" } );
            }

            my $validation = $script_model->validate_steps(
                $existing_job->{steps},
                {
                    schedule => $existing_job->{schedule},
                    job_id   => $job_id,
                    entries  => $job_model->get_all_crontab_entries(),
                }
            );
            unless ( $validation->{valid} ) {
                return $c->render(
                    status  => 400,
                    openapi => { error => "Cannot enable job: " . $validation->{error} }
                );
            }
        }

        my $result = $crontab->safely_modify_crontab(
            sub {
                my ($ct) = @_;

                my $block = $job_model->find_job_block( $ct, $job_id );
                unless ($block) {
                    die "Job not found";
                }

                my $metadata = $job_model->parse_job_metadata($block);
                $job_name = $metadata->{name} || '';

                # Enable event by setting active flag
                my @events = $block->select( -type => 'event' );
                for my $event (@events) {
                    $event->active(1);
                }

                return 1;
            }
        );

        unless ( $result->{success} ) {
            if ( $result->{error} =~ /Job not found/ ) {
                return $c->render(
                    status  => 404,
                    openapi => { error => "Job not found" }
                );
            }
            die $result->{error};
        }

        logaction( 'SYSTEMPREFERENCE', 'MODIFY', $job_id,
            "CrontabPlugin: Enabled job '$job_name'" )
          if $logging;

        return $c->render(
            status  => 200,
            openapi => { success => Mojo::JSON->true }
        );
    }
    catch {
        return $c->render(
            status  => 500,
            openapi => { error => "Failed to enable job: $_" }
        );
    };
}

=head3 disable

Disable a cron job

=cut

sub disable {
    my $c = shift->openapi->valid_input or return;

    if ( my $r = _check_user_allowlist($c) ) { return $r; }

    my $plugin  = Koha::Plugin::Com::OpenFifth::Crontab->new( {} );
    my $logging = $plugin->retrieve_data('enable_logging') // 1;

    my $job_id = $c->validation->param('job_id');

    try {
        my $crontab = Koha::Plugin::Com::OpenFifth::Crontab::Cron::File->new(
            { plugin => $plugin, }
        );
        my $job_model = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new(
            { crontab => $crontab }
        );

        my $job_name;

        my $result = $crontab->safely_modify_crontab(
            sub {
                my ($ct) = @_;

                my $block = $job_model->find_job_block( $ct, $job_id );
                unless ($block) {
                    die "Job not found";
                }

                my $metadata = $job_model->parse_job_metadata($block);
                $job_name = $metadata->{name} || '';

                # Disable event by setting active flag to 0
                my @events = $block->select( -type => 'event' );
                for my $event (@events) {
                    $event->active(0);
                }

                return 1;
            }
        );

        unless ( $result->{success} ) {
            if ( $result->{error} =~ /Job not found/ ) {
                return $c->render(
                    status  => 404,
                    openapi => { error => "Job not found" }
                );
            }
            die $result->{error};
        }

        logaction( 'SYSTEMPREFERENCE', 'MODIFY', $job_id,
            "CrontabPlugin: Disabled job '$job_name'" )
          if $logging;

        return $c->render(
            status  => 200,
            openapi => { success => Mojo::JSON->true }
        );
    }
    catch {
        return $c->render(
            status  => 500,
            openapi => { error => "Failed to disable job: $_" }
        );
    };
}

=head3 backup

Download the most recent crontab backup file

=cut

sub backup {
    my $c = shift->openapi->valid_input or return;

    if ( my $r = _check_user_allowlist($c) ) { return $r; }

    my $plugin = Koha::Plugin::Com::OpenFifth::Crontab->new;

    try {
        my $crontab = Koha::Plugin::Com::OpenFifth::Crontab::Cron::File->new(
            { plugin => $plugin, }
        );

        # Get the most recent backup
        my $backups = $crontab->list_backups();

        unless ($backups && @$backups) {
            return $c->render(
                status  => 404,
                openapi => { error => "No backups available" }
            );
        }

        my $latest_backup = $backups->[0];
        my $backup_file = $latest_backup->{filename};

        # Read the backup file content
        open my $fh, '<', $backup_file or die "Cannot open backup file: $!";
        my $content = do { local $/; <$fh> };
        close $fh;

        # Extract just the filename from the full path
        my $filename = ( split( '/', $backup_file ) )[-1];

        # Return as downloadable file
        return $c->render(
            data => $content,
            format => 'txt',
            content_disposition => "attachment; filename=\"$filename.txt\""
        );
    }
    catch {
        return $c->render(
            status  => 500,
            openapi => { error => "Failed to download backup: $_" }
        );
    };
}

=head3 list_all

List all crontab entries (both plugin-managed and system jobs)

=cut

sub list_all {
    my $c = shift->openapi->valid_input or return;

    if ( my $r = _check_user_allowlist($c) ) { return $r; }

    try {
        my $plugin  = Koha::Plugin::Com::OpenFifth::Crontab->new( {} );
        my $crontab = Koha::Plugin::Com::OpenFifth::Crontab::Cron::File->new(
            { plugin => $plugin, }
        );
        my $job_model = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new(
            { crontab => $crontab }
        );

        my $script_model = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script->new( { crontab => $crontab } );

        # Found once for all the entries: each lookup reads every script
        my $available_scripts = $script_model->get_available_scripts();

        my $entries      = $job_model->get_all_crontab_entries();
        my @entries_data = map {
            my $entry = {
                schedule => $_->{schedule},
                command  => $_->{command},
                enabled => $_->{enabled} ? Mojo::JSON->true : Mojo::JSON->false,
                managed => $_->{managed} ? Mojo::JSON->true : Mojo::JSON->false,
                comments => $_->{comments} || [],
            };

            # Whether a system entry can be migrated: only commands for scripts the
            # policy permits (migrating enforces the same, this is what the UI offers)
            $entry->{migratable} = $script_model->permits( $_->{command}, $available_scripts ) ? Mojo::JSON->true : Mojo::JSON->false
              unless $_->{managed};

            # Add managed job fields if applicable
            if ( $_->{managed} ) {
                $entry->{id}          = $_->{id};
                $entry->{name}        = $_->{name};
                $entry->{description} = $_->{description};
                $entry->{created_at}  = $_->{created};
                $entry->{updated_at}  = $_->{updated};
            }

            $entry;
        } @$entries;

        return $c->render(
            status  => 200,
            openapi => { entries => \@entries_data }
        );
    }
    catch {
        return $c->render(
            status  => 500,
            openapi => { error => "Failed to fetch crontab entries: $_" }
        );
    };
}

=head3 get_environment

Get global environment variables from the crontab

=cut

sub get_environment {
    my $c = shift->openapi->valid_input or return;

    if ( my $r = _check_user_allowlist($c) ) { return $r; }

    try {
        my $plugin  = Koha::Plugin::Com::OpenFifth::Crontab->new( {} );
        my $crontab = Koha::Plugin::Com::OpenFifth::Crontab::Cron::File->new(
            { plugin => $plugin, }
        );
        my $job_model = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->new(
            { crontab => $crontab }
        );

        my $env = $job_model->get_global_environment();

        return $c->render(
            status  => 200,
            openapi => { environment => $env }
        );
    }
    catch {
        return $c->render(
            status  => 500,
            openapi => { error => "Failed to fetch environment: $_" }
        );
    };
}

=head2 Internal Methods

=head3 _fields_error

Validate the free-text fields of a request body (name, description,
schedule, environment) with C<Cron::Job-E<gt>validate_job_fields>,
and refuse any attempt to add or change a job-level environment variable
(C<Cron::Job-E<gt>check_environment_change>). C<$existing_environment> is
the environment the job already has, if it is being updated. Returns an
error string, or undef if the request is acceptable.

=cut

sub _fields_error {
    my ( $job_model, $body, $existing_environment ) = @_;

    # The commands (command or steps) are checked by Cron::Job->request_steps,
    # which also takes the plain form of a cron-escaped "\%"
    my %fields = %$body;
    delete @fields{qw(command steps)};
    my $check = $job_model->validate_job_fields( \%fields );
    return $check->{error} unless $check->{valid};

    $check = $job_model->check_environment_change( $body->{environment}, $existing_environment );
    return $check->{valid} ? undef : $check->{error};
}

=head3 _check_user_allowlist

Check if the current user is authorized to use the plugin

=cut

sub _check_user_allowlist {
    my ($c) = @_;

    # Check if user is logged in
    my $userenv = C4::Context->userenv;
    unless ( $userenv && $userenv->{number} ) {
        return $c->render(
            status  => 401,
            openapi => { error => "Authentication required" }
        );
    }

    # Superlibrarians always have access
    my $is_superlibrarian = $userenv->{flags} && $userenv->{flags} == 1;
    return if $is_superlibrarian;

    # Check allowlist if configured
    my $plugin         = Koha::Plugin::Com::OpenFifth::Crontab->new( {} );
    my $user_allowlist = $plugin->retrieve_data('user_allowlist');

    if ($user_allowlist) {
        my @borrowernumbers = split( /\s*,\s*/, $user_allowlist );
        my $bn              = $userenv->{number};

        if ( grep( /^$bn$/, @borrowernumbers ) ) {
            return;
        }
        else {
            return $c->render(
                status  => 401,
                openapi =>
                  { error => "You are not authorised to use this plugin" }
            );
        }
    }

    # If no allowlist is configured, allow access
    return;
}

1;
