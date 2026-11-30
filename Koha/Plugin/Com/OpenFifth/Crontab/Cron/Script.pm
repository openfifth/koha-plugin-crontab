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

package Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script;

# Script discovery and parsing operations

use Modern::Perl;
use File::Find;
use File::Basename;
use Pod::Usage;
use Try::Tiny;
use C4::Context;
use YAML::XS qw(Load);
use Text::ParseWords qw(shellwords);
use Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job;

# Matches a real call to Koha core's Koha::Script->describe_options( -- the
# only form scripts converted under bug 43546 use -- on a line that isn't a
# comment. Anchored deliberately: a bare "describe_options(" would also match
# prose, a different class's method, or Getopt::Long::Descriptive imported
# directly, none of which carry the args/required conventions parsed here.
# The one command substitution a job command may contain is
# $(date +FORMAT), optionally $(date -d '-7 days' +FORMAT). FORMAT is a run of numeric strftime conversions
# (year, month, day, hour, minute, second, day-of-year, weekday, week
# numbers, epoch seconds) and plain separators. No conversion can produce
# whitespace, a glob character or a leading '-', so the result is safe as an
# unquoted word. Padding/locale-dependent conversions (%e %k %c %x %a %b ...)
# and %n %t %% are deliberately left out.
my $DATE_CONVERSIONS = 'YymdHIMSjuwUWVGgCFTDRs';
my $DATE_LITERALS    = '\-_.:\/0-9';

# The one date arithmetic allowed: -d '[+-]N unit'. GNU date's -d takes free
# text (time zones, @epoch, 'next friday', ...), so only this fixed shape is
# accepted: a sign, 1-4 digits, one space and a unit from a short list.
my $DATE_OFFSET = '[+-][0-9]{1,4} (?:days?|weeks?|months?|years?)';

my $DESCRIBE_OPTIONS_CALL = qr/^[ \t]*[^#\n]*?\bKoha::Script\s*->\s*describe_options\s*\(/m;

=head1 NAME

Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script - Script discovery and parsing

=head1 SYNOPSIS

    my $script = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script->new({
        crontab => $crontab_instance,
    });

    my $scripts = $script->get_available_scripts();
    my $doc = $script->parse_script_documentation('/path/to/script.pl');

=head1 DESCRIPTION

This module handles script discovery from KOHA_CRON_PATH and parsing of
POD documentation and GetOptions specifications.

=head1 METHODS

=cut

=head2 new

Constructor

    my $script = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Script->new({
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

=head2 get_available_scripts

Get list of available scripts from KOHA_CRON_PATH

    my $scripts = $script->get_available_scripts();
    my $scripts = $script->get_available_scripts({ bypass_filter => 1 });

Returns arrayref of hashrefs with script metadata.

By default only scripts the effective script policy permits are returned
(and an empty policy permits none). C<bypass_filter> is for the Configure
page, which needs the candidates an administrator can choose from: it
ignores the I<library> policy but never the I<server> policy. With a server
policy file configured, only the scripts it permits are candidates; with
none, every script under C<KOHA_CRON_PATH> is.

=cut

sub get_available_scripts {
    my ($self, $options) = @_;
    $options ||= {};

    # Get KOHA_CRON_PATH from crontab environment
    my $ct = $self->{crontab}->read();
    return [] unless $ct;

    my $cron_path;
    my @env_lines = $ct->select( -type => 'env' );
    for my $env (@env_lines) {

        # A commented-out "#KOHA_CRON_PATH=..." is not a setting
        next unless $env->active;

        if ( $env->name eq 'KOHA_CRON_PATH' ) {
            $cron_path = $env->value;
            last;
        }
    }

    return [] unless $cron_path && -d $cron_path;

    my @scripts;
    find(
        sub {
            my $abs_path = $File::Find::name;
            my $rel_path = $abs_path;
            $rel_path =~ s/^\Q$cron_path\E//;
            $rel_path = '$KOHA_CRON_PATH' . $rel_path;

            # Only include .pl and .sh files
            if ( -f $abs_path
                && ( $abs_path =~ /\.pl$/ || $abs_path =~ /\.sh$/ ) )
            {
                my $type     = $abs_path =~ /\.pl$/ ? 'perl' : 'shell';
                my $basename = basename($abs_path);

                # Get brief description from POD NAME section for perl scripts
                my $description = '';
                if ( $type eq 'perl' ) {
                    my $doc = $self->parse_script_documentation($abs_path);
                    $description = $doc->{name_brief} || '';
                }

                push @scripts,
                  {
                    name          => $basename,
                    path          => $abs_path,
                    relative_path => $rel_path,
                    type          => $type,
                    description   => $description,
                  };
            }
        },
        $cron_path
    );

    # Sort by name
    @scripts = sort { $a->{name} cmp $b->{name} } @scripts;

    my $effective_policy = $self->_effective_policy();

    # Filter by the script policy. Always: an empty policy means no scripts
    # may be scheduled, never "no policy, so everything". For the Configure
    # page (bypass_filter) the library policy is ignored, since that is what
    # is being chosen, but the server policy is a ceiling that is not: only
    # what it permits can be offered.
    my $filter_entries = $options->{bypass_filter} ? $self->get_server_policy() : $effective_policy;

    if ( !$options->{bypass_filter} || @$filter_entries ) {
        my @filtered_scripts;
        for my $script (@scripts) {
            my $rel_path = $script->{relative_path};
            $rel_path =~ s/^\$KOHA_CRON_PATH\/?//;

            my $permitted = grep { $self->_policy_path_matches( $_->{path}, $rel_path, $script->{name} ) } @$filter_entries;

            if ($permitted) {
                push @filtered_scripts, $script;
            }
            elsif ( $options->{bypass_filter} && $options->{include_restricted} ) {

                # The Configure page lists what the server policy leaves out too,
                # marked so it can show it can't be chosen. Only that listing asks
                # for this; nothing that enforces policy does.
                $script->{server_restricted} = 1;
                push @filtered_scripts, $script;
            }
        }
        @scripts = @filtered_scripts;
    }

    # Attach policy to scripts that matched an *exact* effective policy entry
    # (never a directory-prefix entry)
    for my $script (@scripts) {
        next if $script->{server_restricted};

        my $rel_path = $script->{relative_path};
        $rel_path =~ s/^\$KOHA_CRON_PATH\/?//;

        my ($exact_entry) = grep { $_->{path} eq $rel_path || $_->{path} eq $script->{name} } @$effective_policy;
        if ($exact_entry) {
            $script->{policy} = {
                non_repeatable   => $exact_entry->{non_repeatable}   ? 1  : 0,
                allowed_hours    => $exact_entry->{allowed_hours}    || '',
                required_options => $exact_entry->{required_options} || [],
            };
        }
    }

    return \@scripts;
}

=head2 parse_script_documentation

Parse POD documentation from a Perl script using Pod::Usage

    my $doc = $script->parse_script_documentation('/path/to/script.pl');

Returns hashref with: name_brief, usage_text

=cut

sub parse_script_documentation {
    my ( $self, $script_path ) = @_;

    return {} unless -f $script_path;

    my %doc = (
        name_brief => '',
        usage_text => '',
    );

    # Extract brief description from DESCRIPTION section
    try {
        my $name_output = '';
        open my $name_fh, '>', \$name_output;
        pod2usage(
            -input    => $script_path,
            -output   => $name_fh,
            -sections => 'DESCRIPTION',
            -verbose  => 99,
            -exitval  => 'NOEXIT'
        );
        close $name_fh;

        $doc{name_brief} = $name_output;
    }
    catch {
        # If DESCRIPTION section fails, that's okay
    };

    # Extract full usage documentation (verbose level 1)
    try {
        my $usage_output = '';
        open my $usage_fh, '>', \$usage_output;
        pod2usage(
            -input   => $script_path,
            -output  => $usage_fh,
            -verbose => 1,
            -exitval => 'NOEXIT'
        );
        close $usage_fh;

        $doc{usage_text} = $usage_output;
    }
    catch {
        warn "Failed to extract POD from $script_path: $_";
        $doc{usage_text} = "No documentation available.\n";
    };

    return \%doc;
}

=head2 parse_script_options

Parse command-line options from a Perl script's GetOptions call and detect
positional @ARGV usage.

    my $result = $script->parse_script_options('/path/to/script.pl');

Returns hashref with:
  options => arrayref of option hashrefs (name, short_name, type,
             negatable, incremental, repeatable, dest_type)
  positional_args => arrayref of detected positional argument patterns
  uses_describe_options => 1 if the script declares its options through
             Koha::Script->describe_options (so its C<required> flags and
             positional C<args> are authoritative), 0 for plain GetOptions

For backwards compatibility, when called in list context on code that
previously expected an arrayref, the options arrayref is returned.

=cut

sub parse_script_options {
    my ( $self, $script_path ) = @_;

    return { options => [], positional_args => [], uses_describe_options => 0 } unless -f $script_path;

    open my $fh, '<', $script_path or return { options => [], positional_args => [], uses_describe_options => 0 };
    my @lines = <$fh>;
    close $fh;

    my $content = join( '', @lines );

    my ( @options, @positional_args );
    my $uses_describe_options = 0;

    # Only executable code counts: a mention of describe_options in a
    # comment or in POD must not divert a plain-GetOptions script onto the
    # describe_options path (which would drop its options).
    my $code = $self->_strip_pod_and_end($content);

    if ( $code =~ $DESCRIBE_OPTIONS_CALL ) {
        $uses_describe_options = 1;

        # Scripts converted to Koha core's Koha::Script->describe_options
        # convention (bug 43546) can declare required-ness reliably --
        # unlike plain GetOptions, this is a real static signal, not an
        # inference.
        my ( $parsed_options, $positional ) = $self->_parse_describe_options_block($code);
        @options = @$parsed_options;

        # position/source/label match the shape _detect_argv_usage's
        # heuristic entries already use (consumed as-is by the UI);
        # required/min/name/variadic are new, since the heuristic has no
        # required-ness signal to offer for plain-GetOptions scripts.
        @positional_args = $positional ? ( {
            position => 0,
            source   => 'describe_options args',
            label    => $positional->{name} || 'Argument',
            required => 1,
            min      => $positional->{min},
            name     => $positional->{name},
            variadic => $positional->{variadic},
        } ) : ();
    } else {
        @options         = $self->_parse_getoptions_block($content);
        @positional_args = $self->_detect_argv_usage( $content, \@lines );
    }

    return {
        options               => \@options,
        positional_args       => \@positional_args,
        uses_describe_options => $uses_describe_options,
    };
}

=head2 _parse_getoptions_block

Extract and parse GetOptions specifications from script content.
Handles both hash-style and list-style GetOptions calls, single and
double-quoted specs, and the full Getopt::Long spec syntax including
negatable (!), incremental (+), array (@) and hash (%) destination types.

=cut

sub _parse_getoptions_block {
    my ( $self, $content ) = @_;

    # Extract GetOptions block(s)
    my $getoptions_block = '';
    my $in_getoptions    = 0;

    for my $line ( split /\n/, $content ) {
        if ( $line =~ /GetOptions\s*\(/i ) {
            $in_getoptions = 1;
        }

        if ($in_getoptions) {
            $getoptions_block .= $line . "\n";
            if (   $line =~ /\)\s*;/
                || $line =~ /\)\s*\|\|\s*/
                || $line =~ /\)\s+or\s+/i )
            {
                last;
            }
        }
    }

    return () unless $getoptions_block;

    # Extract all single or double-quoted strings from the block
    my @specs;
    while ( $getoptions_block =~ /(?:'([^']+)'|"([^"]+)")/g ) {
        push @specs, ( $1 // $2 );
    }

    my @options;
    for my $spec (@specs) {
        my $parsed = $self->_parse_option_spec($spec);

        # required is never inferred for plain GetOptions (see
        # _parse_option_spec) -- set explicitly false so every option
        # returned by parse_script_options carries the key, regardless of
        # which convention the script uses.
        push @options, { %$parsed, required => 0 } if $parsed;
    }

    return @options;
}

=head2 _parse_option_spec

Parse a single Getopt::Long option specification string.

Supported spec format:
  name[|alias]...[!+][=:][type][repeat]

Where:
  name|alias  - option names separated by |
  !           - negatable (allows --no-name)
  +           - incremental (each use increments value)
  = or :      - value required (=) or optional (:)
  type        - s (string), i (integer), o (extended integer), f (float)
  repeat      - @ (array destination) or % (hash destination)

=cut

sub _parse_option_spec {
    my ( $self, $spec ) = @_;

    # Full Getopt::Long spec regex
    # Group 1: name and aliases (e.g. "verbose|v|V" or "help|h|?")
    # Group 2: negatable (!) or incremental (+)
    # Group 3: = or : (required/optional value)
    # Group 4: type code (s, i, o, f) or default number or +
    # Group 5: destination type (@ or %)
    return
      unless $spec =~ /^([\w][\w-]*(?:\|[\w?][\w-]*)*)([!+])?(?:([=:])([siof]|\d+|\+))?([%\@])?$/;

    my $names_str = $1;
    my $modifier  = $2 || '';
    my $req_char  = $3 || '';
    my $type_code = $4 || '';
    my $dest_char = $5 || '';

    # Split names into primary + aliases
    my @names      = split /\|/, $names_str;
    my $name       = $names[0];
    my $short_name = '';

    # Find the first single-character alias as short_name
    for my $n ( @names[ 1 .. $#names ] ) {
        if ( length($n) == 1 ) {
            $short_name = $n;
            last;
        }
    }

    my $type        = 'boolean';
    my $negatable   = 0;
    my $incremental = 0;
    my $repeatable  = 0;
    my $dest_type   = 'scalar';

    # Handle negatable
    if ( $modifier eq '!' ) {
        $negatable = 1;
        $type      = 'boolean';
    }

    # Handle incremental
    elsif ( $modifier eq '+' ) {
        $incremental = 1;
        $type        = 'incremental';
    }

    # Handle value types
    if ($req_char) {
        if    ( $type_code eq 's' ) { $type = 'string'; }
        elsif ( $type_code eq 'i' ) { $type = 'integer'; }
        elsif ( $type_code eq 'o' ) { $type = 'integer'; }
        elsif ( $type_code eq 'f' ) { $type = 'float'; }
    }

    # Handle destination type
    if ( $dest_char eq '@' ) {
        $dest_type  = 'array';
        $repeatable = 1;
    }
    elsif ( $dest_char eq '%' ) {
        $dest_type  = 'hash';
        $repeatable = 1;
    }

    return {
        name           => $name,
        short_name     => $short_name,
        aliases        => \@names,
        type           => $type,
        negatable      => $negatable,
        incremental    => $incremental,
        repeatable     => $repeatable,
        dest_type      => $dest_type,
        optional_value => ( $req_char eq ':' ? 1 : 0 ),
    };
}

=head2 _strip_pod_and_end

Return C<$content> with POD blocks (C<=head1> ... C<=cut>) and anything
after C<__END__>/C<__DATA__> removed, so describe_options detection only
sees executable code.

=cut

sub _strip_pod_and_end {
    my ( $self, $content ) = @_;

    $content =~ s/^__(?:END|DATA)__\s*\n.*\z//ms;
    $content =~ s/^=[a-zA-Z]\w*.*?^=cut\b[^\n]*\n?//gms;
    return $content;
}

=head2 _parse_describe_options_block

Extract and parse a C<Koha::Script-E<gt>describe_options(...)> call from
script content -- the convention scripts converted under Koha core bug
43546 use in place of plain C<GetOptions>. Each option is declared as
C<[ 'spec', 'description', { constraints } ]>; the spec mini-language
itself is unchanged from Getopt::Long, but unlike Getopt::Long, an option
here may carry an explicit C<{ required =E<gt> 1 }> constraint -- a
genuine, reliable static signal, not an inference (which is why it was
deliberately removed from C<_parse_option_spec>). A trailing bare hashref
may also declare a positional-argument requirement via C<< args => { min,
name, variadic } >>, something Getopt::Long::Descriptive has no way to
express as a named option.

    my ( $options, $positional ) = $self->_parse_describe_options_block($content);

Returns C<( \@options, $positional )>. C<@options> is shaped like
C<_parse_getoptions_block>'s output (name, short_name, type, negatable,
incremental, repeatable, dest_type, required). C<$positional> is C<undef>
if no C<args> block was found, or a hashref C<{ min, name, variadic }> if
one was.

=cut

sub _parse_describe_options_block {
    my ( $self, $content ) = @_;

    my $args_text = $self->_extract_balanced_call( $content, $DESCRIBE_OPTIONS_CALL );
    return ( [], undef ) unless defined $args_text;

    my @options;
    my $positional;

    for my $element ( $self->_split_top_level($args_text) ) {
        my $trimmed = $element;
        $trimmed =~ s/^\s+|\s+$//g;
        next unless length $trimmed;

        if ( $trimmed =~ /^\[/ ) {

            # an option arrayref: [ 'spec', 'description', { constraints } ]
            ( my $inner = $trimmed ) =~ s/^\[\s*//;
            $inner =~ s/\s*\]$//;
            my @parts = $self->_split_top_level($inner);

            my ($spec) = $self->_extract_quoted_strings( $parts[0] // '' );
            next unless defined $spec;

            my $parsed = $self->_parse_option_spec($spec) or next;

            my $constraint_text = join( '', grep { /^\s*\{/ } @parts[ 1 .. $#parts ] );
            my $required = ( $constraint_text =~ /required\s*=>\s*1/ ) ? 1 : 0;

            push @options, { %$parsed, required => $required };
        } elsif ( $trimmed =~ /^\{/ ) {

            # the trailing meta hashref: { epilog => ..., args => { ... } }
            if ( $trimmed =~ /args\s*=>\s*\{([^}]*)\}/ ) {
                my $args_block = $1;
                my ($min)    = ( $args_block =~ /min\s*=>\s*(\d+)/ );
                my ($name)   = $self->_extract_quoted_strings($args_block);
                my $variadic = ( $args_block =~ /variadic\s*=>\s*1/ ) ? 1 : 0;
                $positional = { min => ( defined $min ? $min + 0 : 0 ), name => $name, variadic => $variadic };
            }
        }
    }

    return ( \@options, $positional );
}

=head2 _extract_balanced_call

Given script content and a regex matching through a call's opening
paren (e.g. C<qr/describe_options\s*\(/>), return the text of that call's
argument list -- from just after the opening paren to just before its
matching closing paren -- found via a quote-aware, bracket-depth-balanced
scan. A single-line "ends with );" heuristic (as C<_parse_getoptions_block>
uses) isn't enough here, since a describe_options() call spans multiple
nested C<[...]>/C<{...}> groups with commas and parentheses inside
description text.

    my $args_text = $self->_extract_balanced_call( $content, qr/describe_options\s*\(/ );

Returns undef if no match is found, or if the brackets never balance.

=cut

sub _extract_balanced_call {
    my ( $self, $content, $start_regex ) = @_;

    return undef unless $content =~ $start_regex;
    my $start = $+[0];

    my $depth = 1;
    my $i     = $start;
    my $len   = length($content);
    my $in_quote;

    while ( $i < $len && $depth > 0 ) {
        my $c = substr( $content, $i, 1 );

        if ( defined $in_quote ) {
            if ( $c eq '\\' ) { $i++; }
            elsif ( $c eq $in_quote ) { $in_quote = undef; }
        } else {
            if    ( $c eq q(') || $c eq q(") ) { $in_quote = $c; }
            elsif ( $c eq '(' || $c eq '[' || $c eq '{' ) { $depth++; }
            elsif ( $c eq ')' || $c eq ']' || $c eq '}' ) { $depth--; }
        }
        $i++;
    }

    return undef if $depth != 0;
    return substr( $content, $start, $i - $start - 1 );
}

=head2 _split_top_level

Split a bracket-balanced argument-list string (as returned by
C<_extract_balanced_call>) into its top-level comma-separated elements,
respecting quote and bracket nesting -- so a comma inside a quoted
description (e.g. "LOGIN, DIGEST-MD5") or inside a nested C<[...]>/C<{...}>
never causes a false split.

    my @parts = $self->_split_top_level($args_text);

=cut

sub _split_top_level {
    my ( $self, $text ) = @_;

    my @parts;
    my $depth = 0;
    my $buf   = '';
    my $in_quote;
    my $i   = 0;
    my $len = length($text);

    while ( $i < $len ) {
        my $c = substr( $text, $i, 1 );
        if ( defined $in_quote ) {
            $buf .= $c;
            if ( $c eq '\\' ) {
                $i++;
                $buf .= substr( $text, $i, 1 );
            } elsif ( $c eq $in_quote ) { $in_quote = undef; }
        } else {
            if    ( $c eq q(') || $c eq q(") ) { $in_quote = $c; $buf .= $c; }
            elsif ( $c =~ /[\(\[\{]/ )         { $depth++;       $buf .= $c; }
            elsif ( $c =~ /[\)\]\}]/ )         { $depth--;       $buf .= $c; }
            elsif ( $c eq ',' && $depth == 0 ) {
                push @parts, $buf;
                $buf = '';
            } else {
                $buf .= $c;
            }
        }
        $i++;
    }
    push @parts, $buf if $buf =~ /\S/;

    return @parts;
}

=head2 _extract_quoted_strings

Return every single- or double-quoted string literal found in C<$text>, in
order. Callers only need the raw contents, so nothing is unescaped beyond
not letting an escaped quote terminate the match early.

    my @strings = $self->_extract_quoted_strings($text);

=cut

sub _extract_quoted_strings {
    my ( $self, $text ) = @_;

    my @out;
    while ( $text =~ /'((?:[^'\\]|\\.)*)'|"((?:[^"\\]|\\.)*)"/g ) {
        push @out, ( defined $1 ? $1 : $2 );
    }
    return @out;
}

=head2 _detect_argv_usage

Detect direct @ARGV usage in the script that indicates positional arguments
not declared in GetOptions.

=cut

sub _detect_argv_usage {
    my ( $self, $content, $lines ) = @_;

    my @positional_args;

    # Track the highest ARGV index accessed
    my $max_index = -1;
    while ( $content =~ /\$ARGV\[(\d+)\]/g ) {
        my $idx = $1;
        $max_index = $idx if $idx > $max_index;
    }

    if ( $max_index >= 0 ) {
        for my $i ( 0 .. $max_index ) {
            push @positional_args, {
                position => $i,
                source   => "\$ARGV[$i]",
                label    => _argv_context_label( $content, "\$ARGV[$i]" ),
            };
        }
    }

    # Detect shift @ARGV / shift(@ARGV) patterns
    my $shift_count = 0;
    while ( $content =~ /shift\s*[\(]?\s*\@ARGV\s*[\)]?/g ) {
        $shift_count++;
    }

    # Only add shift-based positional args if we didn't already find index-based ones
    if ( $shift_count > 0 && $max_index < 0 ) {
        for my $i ( 0 .. $shift_count - 1 ) {
            push @positional_args, {
                position => $i,
                source   => 'shift @ARGV',
                label    => _shift_context_label( $lines, $i ),
            };
        }
    }

    # Detect foreach/for @ARGV loops (variable-length positional args)
    if ( $content =~ /for(?:each)?\s+(?:my\s+\$\w+\s+)?\(\s*\@ARGV\s*\)/
        || $content =~ /for(?:each)?\s+(?:my\s+)?\$\w+\s+\(\s*\@ARGV\s*\)/ )
    {
        unless (@positional_args) {
            push @positional_args, {
                position => 0,
                source   => '@ARGV loop',
                label    => 'Positional argument(s)',
                variadic => 1,
            };
        }
    }

    # Detect bare @ARGV usage in assignments (e.g., my @files = @ARGV)
    if ( $content =~ /[\@\$]\w+\s*=\s*\@ARGV\b/ && !@positional_args ) {
        push @positional_args, {
            position => 0,
            source   => '@ARGV assignment',
            label    => 'Positional argument(s)',
            variadic => 1,
        };
    }

    return @positional_args;
}

sub _argv_context_label {
    my ( $content, $argv_expr ) = @_;

    # Try to find the variable name assigned from $ARGV[N]
    my $escaped = quotemeta($argv_expr);
    if ( $content =~ /(?:my\s+)?\$(\w+)\s*=\s*$escaped/ ) {
        my $var_name = $1;
        $var_name =~ s/_/ /g;
        return ucfirst($var_name);
    }

    return 'Positional argument';
}

sub _shift_context_label {
    my ( $lines, $occurrence_idx ) = @_;

    my $count = 0;
    for my $line (@$lines) {
        if ( $line =~ /shift\s*[\(]?\s*\@ARGV\s*[\)]?/ ) {
            if ( $count == $occurrence_idx ) {
                # Try to extract variable name from same line
                if ( $line =~ /(?:my\s+)?\$(\w+)\s*=\s*shift/ ) {
                    my $var_name = $1;
                    $var_name =~ s/_/ /g;
                    return ucfirst($var_name);
                }
                last;
            }
            $count++;
        }
    }

    return 'Positional argument';
}

=head2 validate_command

Validate that a command uses an approved script from the available scripts list

    my $result = $script->validate_command($command);

Returns hashref with: valid => 1/0, error => string (if invalid), script => matched script hashref (if valid)

=cut

sub validate_command {
    my ( $self, $command, $available_scripts ) = @_;

    return { valid => 0, error => "Command is required" } unless $command;

    # Reject anything that is not a plain "script args... [redirections]"
    # line before matching the script: the approved-list check below only
    # looks at the first word, so without this a command like
    # "approved.pl; anything-else" or "approved.pl $(anything-else)" would
    # satisfy the allowlist while running arbitrary shell.
    my $parsed = $self->parse_command($command);
    return { valid => 0, error => $parsed->{error} } unless $parsed->{valid};

    # The script path is the first word of the command
    my $script_path = $parsed->{words}[0];

    return { valid => 0, error => "Empty command" } unless defined $script_path && length $script_path;

    # Get list of available scripts (a caller checking many commands passes the
    # list it already has: finding and reading every script is not cheap)
    $available_scripts ||= $self->get_available_scripts();

    # Try to match against available scripts. A script may be referenced
    # either by its $KOHA_CRON_PATH-relative form (as the plugin writes it)
    # or by its raw resolved absolute path (as pre-existing/system crontab
    # entries typically do) - both are equally valid references to the same
    # approved script.
    my $matched_script;
    for my $script (@$available_scripts) {
        if ( $script->{relative_path} eq $script_path || $script->{path} eq $script_path ) {
            $matched_script = $script;
            last;
        }
    }

    unless ($matched_script) {
        return {
            valid => 0,
            error => "No scripts are permitted yet. An administrator needs to choose which scripts can be scheduled "
                . "(Configure > Script Policy, or a server policy file). Provided: $script_path"
        } unless @$available_scripts;

        return {
            valid => 0,
            error =>
"Command must use a script from the approved list. Use the script browser to select a valid script. Provided: $script_path"
        };
    }

    # Command is valid
    return {
        valid  => 1,
        script => $matched_script,
        policy => $self->_policy_with_script_declared_required($matched_script),
    };
}

=head2 parse_command

Tokenize a cron command line into words, accepting only a deliberately
small, safe subset of shell syntax: plain words, single/double quoted
strings, backslash escapes, simple C<$NAME>/C<${NAME}> variable references
(e.g. C<$KOHA_CRON_PATH>), and file redirections (C<E<gt>>, C<E<gt>E<gt>>,
C<2E<gt>&1>, C<E<lt>>). Anything that would run a second command or change
what runs -- C<;>, C<|>, C<&&>, C<||>, a lone C<&>, backticks, C<$(...)>,
subshells, here-documents, process substitution -- or that cannot live on a
single crontab line (newline, CR, NUL) is rejected.

    my $parsed = $script->parse_command($command);

Returns C<< { valid => 1, words => [...], redirects => [...] } >>, where
C<words> excludes redirection operators and their targets, or
C<< { valid => 0, error => '...' } >>.

=cut

sub parse_command {
    my ( $self, $command ) = @_;

    return { valid => 0, error => 'Command is required' } unless defined $command && length $command;
    return { valid => 0, error => 'Command must be a single line (no newline, carriage return or NUL characters)' }
        if $command =~ /[\r\n\0]/;

    my @chars = split //, $command;
    my $n     = scalar @chars;
    my $i     = 0;
    my ( @words, @redirects );

    my $fail = sub { die { msg => "Command contains unsupported shell syntax: $_[0]" } };

    # Read one word starting at $i, stopping (without consuming) at
    # whitespace or an unquoted shell metacharacter.
    my $has_date = 0;

    # At a '$': if a closed-grammar date token starts here, consume it and
    # return its text; if it merely looks like a date substitution, refuse
    # with a specific reason; otherwise return undef.
    my $date_token = sub {
        my $rest = substr( $command, $i );
        return unless $rest =~ /^\$\(\s*date\b/;
        if ( $rest =~ /^(\$\(date (?:-d '$DATE_OFFSET' )?\+%[$DATE_CONVERSIONS](?:%[$DATE_CONVERSIONS]|[$DATE_LITERALS])*\))/ ) {
            $i += length $1;
            $has_date = 1;
            return $1;
        }
        $fail->( "only \$(date +FORMAT) or \$(date -d '-N days' +FORMAT) is allowed as a command substitution "
                . "(offset: a sign, 1-4 digits and days, weeks, months or years, in single quotes, written -7 days not '7 days ago'; "
                . "FORMAT: numeric conversions such as %Y %m %d %H %M %S and plain separators); no other date options" );
    };

    my $read_word = sub {
        my $buf  = '';
        my $have = 0;
        $has_date = 0;
        while ( $i < $n ) {
            my $c = $chars[$i];
            last if $c =~ /\s/ || $c =~ /[;|&<>()]/;

            if ( $c eq '`' ) { $fail->('backtick command substitution') }

            # A word starting with an unquoted '#' is a comment to the shell:
            # everything after it would silently not run.
            $fail->("'#' starting a word (a comment: the rest of the line would not run)") if $c eq '#' && !$have && $buf eq '';

            if ( $c eq '\\' ) {
                $i++;
                $fail->('trailing backslash') if $i >= $n;
                $buf .= $chars[$i];
                $have = 1;
                $i++;
                next;
            }

            if ( $c eq "'" ) {
                my $end = $i + 1;
                $end++ while $end < $n && $chars[$end] ne "'";
                $fail->('unterminated single quote') if $end >= $n;
                my $quoted = join( '', @chars[ $i + 1 .. $end - 1 ] );
                $fail->("\$(date ...) inside single quotes (single quotes do not expand it: use double quotes)")
                    if $quoted =~ /\$\(\s*date\b/;
                $buf .= $quoted;
                $have = 1;
                $i    = $end + 1;
                next;
            }

            if ( $c eq '"' ) {
                $i++;
                my $closed = 0;
                while ( $i < $n ) {
                    my $d = $chars[$i];
                    if ( $d eq '"' ) { $closed = 1; $i++; last; }
                    if ( $d eq '\\' ) {
                        $i++;
                        $fail->('unterminated double quote') if $i >= $n;
                        $buf .= $chars[$i];
                        $i++;
                        next;
                    }
                    $fail->('backtick command substitution') if $d eq '`';
                    if ( $d eq '$' ) {
                        if ( defined( my $token = $date_token->() ) ) { $buf .= $token; next; }
                        my $next = $i + 1 < $n ? $chars[ $i + 1 ] : '';
                        $fail->('command substitution or special parameter expansion')
                            unless $next =~ /[A-Za-z_]/ || ( $next eq '{' );
                    }
                    $buf .= $d;
                    $i++;
                }
                $fail->('unterminated double quote') unless $closed;
                $have = 1;
                next;
            }

            if ( $c eq '$' ) {
                if ( defined( my $token = $date_token->() ) ) { $buf .= $token; $have = 1; next; }
                my $next = $i + 1 < $n ? $chars[ $i + 1 ] : '';
                if ( $next eq '{' ) {
                    my $rest = join( '', @chars[ $i .. $n - 1 ] );
                    $fail->('parameter expansion other than ${NAME}') unless $rest =~ /^\$\{[A-Za-z_]\w*\}/;
                } elsif ( $next !~ /[A-Za-z_]/ ) {
                    $fail->('command substitution or special parameter expansion');
                }
            }

            $buf .= $c;
            $have = 1;
            $i++;
        }
        return ( $buf, $have, $has_date );
    };

    my $skip_space = sub { $i++ while $i < $n && $chars[$i] =~ /\s/ };

    my $parsed_ok = eval {
        while (1) {
            $skip_space->();
            last if $i >= $n;
            my $c = $chars[$i];

            # Redirection, optionally preceded by a file-descriptor number
            # ("2>&1", "2>file") or the "&>" shorthand.
            my $j = $i;
            $j++ while $j < $n && $chars[$j] =~ /\d/;
            my $is_fd_redirect = $j > $i && $j < $n && $chars[$j] =~ /[<>]/;

            if ( $is_fd_redirect || $c eq '>' || $c eq '<' || ( $c eq '&' && $i + 1 < $n && $chars[ $i + 1 ] eq '>' ) ) {
                my $op = '';
                if ($is_fd_redirect) {
                    $op = join( '', @chars[ $i .. $j - 1 ] );
                    $i  = $j;
                }
                if ( $chars[$i] eq '&' ) { $op .= '&'; $i++; }
                my $dir = $chars[$i];
                $op .= $dir;
                $i++;
                if ( $dir eq '>' && $i < $n && $chars[$i] eq '>' ) { $op .= '>'; $i++; }
                if ( $dir eq '<' && $i < $n && $chars[$i] =~ /[<(&]/ ) {
                    $fail->( $chars[$i] eq '<' ? 'here-document' : $chars[$i] eq '(' ? 'process substitution' : 'input descriptor duplication' );
                }

                # fd duplication / close: ">&1", ">&2", ">&-"
                if ( $dir eq '>' && $i < $n && $chars[$i] eq '&' && $op !~ /&/ ) {
                    my $rest = join( '', @chars[ $i + 1 .. $n - 1 ] );
                    if ( $rest =~ /^(\d+|-)(?=\s|$)/ ) {
                        $i += 1 + length $1;
                        push @redirects, $op . '&' . $1;
                        next;
                    }
                    $fail->('file-descriptor duplication');
                }

                $skip_space->();
                my ( $target, $have ) = $read_word->();
                $fail->('redirection without a target') unless $have;
                push @redirects, "$op $target";
                next;
            }

            if ( $c =~ /[;|&()]/ ) {
                my %names = ( ';' => "';' (command chaining)", '|' => "'|' (pipe or '||')", '&' => "'&' (background or '&&')", '(' => "'(' (subshell)", ')' => "')'" );
                $fail->( $names{$c} );
            }

            my ( $word, $have, $dated ) = $read_word->();
            if ($dated) {

                # The date is a value: never the script, never part of an
                # option's name (the text before its first '=').
                $fail->('$(date ...) as the script to run') unless @words;
                my ($name_part) = split /=/, $word, 2;
                $fail->('$(date ...) inside an option name') if $word =~ /^-/ && $name_part =~ /\$\(date /;
            }
            push @words, $word if $have;
        }
        1;
    };

    unless ($parsed_ok) {
        my $err = $@;
        return { valid => 0, error => ref $err eq 'HASH' ? $err->{msg} : "Command could not be parsed: $err" };
    }

    return { valid => 0, error => 'Empty command' } unless @words;

    return { valid => 1, words => \@words, redirects => \@redirects };
}

=head2 check_positional_args

Check that a command supplies at least the number of bare (positional)
arguments its script declares via C<args =E<gt> { min =E<gt> N }> in
C<Koha::Script-E<gt>describe_options>. Mirrors what core itself enforces at
runtime, so a job that would die immediately with "At least N ... required"
is rejected when it is saved rather than failing silently from cron.

Option tokens (and the values they consume) are skipped using the script's
parsed option list, honouring C<--> as end-of-options, C<--opt=value>,
C<--no-opt>, short aliases and legacy single-dash long options, and
Getopt::Long's rule that an optional-value (C<:s>) option only takes the next
word when it does not start with C<->. Redirections are not arguments.

    my $result = $script->check_positional_args( $script_info, $command );

Returns C<< { valid => 1 } >> or C<< { valid => 0, error => '...' } >>.
Scripts with no declared positional requirement always pass.

=cut

sub check_positional_args {
    my ( $self, $script_info, $command ) = @_;

    return { valid => 1 } unless $script_info && ( $script_info->{type} // '' ) eq 'perl';

    my $parsed_opts = $self->parse_script_options( $script_info->{path} );
    my ($requirement) = grep { $_->{required} && $_->{min} } @{ $parsed_opts->{positional_args} };
    return { valid => 1 } unless $requirement;

    my $parsed = $self->parse_command($command);
    return { valid => 0, error => $parsed->{error} } unless $parsed->{valid};

    my @args = @{ $parsed->{words} };
    shift @args;    # the script itself

    my ( %by_name, %is_negatable );
    for my $opt ( @{ $parsed_opts->{options} } ) {
        $by_name{$_} = $opt for @{ $opt->{aliases} || [ $opt->{name} ] };
        if ( $opt->{negatable} ) {
            $by_name{"no-$_"} = $opt for @{ $opt->{aliases} || [ $opt->{name} ] };
            $by_name{"no$_"}  = $opt for @{ $opt->{aliases} || [ $opt->{name} ] };
        }
    }

    my $takes_value = sub {
        my ( $opt, $next ) = @_;
        return 0 unless $opt && $opt->{type} =~ /^(?:string|integer|float)$/;
        return 1 unless $opt->{optional_value};

        # Getopt::Long: an optional value is only taken when the next word
        # doesn't look like an option (and, for numeric types, is a number)
        return 0 unless defined $next && $next !~ /^-/;
        return 0 if $opt->{type} eq 'integer' && $next !~ /^\d+$/;
        return 0 if $opt->{type} eq 'float'   && $next !~ /^[\d.]+$/;
        return 1;
    };

    my $count       = 0;
    my $end_of_opts = 0;
    while (@args) {
        my $word = shift @args;

        if ($end_of_opts) { $count++; next; }
        if ( $word eq '--' ) { $end_of_opts = 1; next; }

        if ( $word =~ /^--?([^-=][^=]*)(=.*)?$/s ) {
            my ( $name, $inline ) = ( $1, $2 );
            my $opt = $by_name{$name};
            shift @args if $opt && !defined $inline && $takes_value->( $opt, $args[0] ) && @args;
            next;
        }

        $count++;
    }

    my $min = $requirement->{min};
    if ( $count < $min ) {
        my $name = $requirement->{name} || 'argument';
        return {
            valid => 0,
            error => "At least $min $name " . ( $min == 1 ? 'argument' : 'arguments' ) . " required (got $count)",
        };
    }

    return { valid => 1 };
}

=head2 permits

Whether a command is one the script policy lets the plugin manage: a single
safe command line for a script that is on the approved list. Anything else (a
script that isn't permitted, a command that isn't a script at all, or one with
shell syntax) is not, and a system entry like that can't be migrated.

    my $ok = $script->permits( $command, $available_scripts );

C<$available_scripts> is optional: the result of C<get_available_scripts>, for
checking many commands without finding the scripts again for each.

A line that chains several commands with C<&&> counts when every one of them
is permitted (see C<chain_steps>). This only asks the command-level gate, the
same one migrating applies, so what the UI offers and what the server accepts
agree.

=cut

sub permits {
    my ( $self, $command, $available_scripts ) = @_;

    my ($steps) = $self->chain_steps( $command, $available_scripts );
    return $steps ? 1 : 0;
}

=head2 chain_steps

The steps of an existing command line, for migrating a system entry. A line
that is already one safe command is one step (a C<&&> inside quotes is just an
argument). Otherwise it is split on whitespace-delimited C<&&> (see
C<Cron::Job::split_chain>) and B<every> piece must be a safe command for a
script the policy permits, exactly as C<validate_command> requires of a
single command. The split is only a proposal: a piece is accepted only if the
strict single-command lexer consumes it whole, so a C<&&> that is really inside
quotes, C<;>, C<|>, C<||>, a lone C<&>, substitution, a comment or any other
syntax in any piece leaves the entry unmigratable.

    my ( $steps, $error ) = $script->chain_steps( $command, $available_scripts );

Returns an arrayref of steps, or C<(undef, $error)> naming the step at fault.

=cut

sub chain_steps {
    my ( $self, $command, $available_scripts ) = @_;

    return ( undef, 'Command is required' ) unless defined $command && length $command;

    $available_scripts ||= $self->get_available_scripts();

    my $whole = $self->validate_command( $command, $available_scripts );
    ( my $single = $command ) =~ s/^\s+|\s+$//g;
    return ( [$single], undef ) if $whole->{valid};

    my $pieces = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->split_chain($command);
    unless ( $pieces && @$pieces > 1 ) {
        return ( undef, 'A chain can have at most ' . Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->max_steps . ' steps, none of them empty' )
            if !$pieces && $command =~ /(?<!\S)&&(?!\S)/;
        return ( undef, $whole->{error} );
    }

    my $n = 0;
    for my $piece (@$pieces) {
        $n++;
        my $check = $self->validate_command( $piece, $available_scripts );
        return ( undef, "Step $n: $check->{error}" ) unless $check->{valid};
    }

    return ( $pieces, undef );
}

=head2 job_policy_error

Everything that must hold for a job to run beyond its command being an
approved script: the script's declared minimum bare arguments, and the
policy's C<non_repeatable>, C<allowed_hours> and C<required_options>. Enabling
a job and restoring a backup both ask this of each job they would activate, so
the two cannot drift apart.

    my $validation = $script->validate_command($command);
    my $error = $script->job_policy_error( $validation, $command, $schedule, $job_id, $entries );

C<$validation> is the result of C<validate_command> (which must have been
valid), C<$job_id> is the job being checked so it isn't counted as a duplicate
of itself, and C<$entries> is the list of all crontab entries to look for
duplicates among (as C<Cron::Job-E<gt>get_all_crontab_entries> returns).

Returns an error message, or undef if the job passes.

=cut

sub job_policy_error {
    my ( $self, $validation, $command, $schedule, $job_id, $entries, $skip_positional ) = @_;

    my $check;
    unless ($skip_positional) {
        $check = $self->check_positional_args( $validation->{script}, $command );
        return $check->{error} unless $check->{valid};
    }

    my $policy = $validation->{policy} or return;

    if ( $policy->{non_repeatable} ) {
        $check = $self->check_non_repeatable( $validation->{script}, $entries || [], $job_id );
        return $check->{error} unless $check->{valid};
    }

    if ( $policy->{allowed_hours} ) {
        $check = $self->check_allowed_hours( $policy->{allowed_hours}, $schedule );
        return $check->{error} unless $check->{valid};
    }

    if ( $policy->{required_options} && @{ $policy->{required_options} } ) {
        $check = $self->check_required_options( $policy->{required_options}, $command, $validation->{script}{path} );
        return $check->{error} unless $check->{valid};
    }

    return;
}

=head2 validate_steps

The one gate for what a job will run: a list of steps (one command, or a
chain of them run in order, each only if the previous succeeded). Every step
is held to everything a single command is -- C<validate_command> (one safe
command line for an approved script), the script's declared minimum
arguments, and the policy's C<non_repeatable>, C<allowed_hours> and
C<required_options> -- and a C<non_repeatable> script may appear only once in
the chain. Adding, updating, migrating and enabling a job and restoring a
backup all call this, so no path can run a step the others would refuse.

    my $check = $script->validate_steps( \@steps, {
        schedule => $schedule,   # the job's schedule (for allowed_hours)
        job_id   => $job_id,     # the job itself, not counted as a duplicate
        entries  => $entries,    # all crontab entries, for non_repeatable
        soft     => 1,           # see below
    } );

With C<soft>, a job that can no longer be resolved to approved scripts (the
policy tightened since it was saved) and a step missing its declared
positional arguments do not block an edit that is not about its commands;
steps that do resolve are still held to the policy.

Returns C<< { valid => 1, validations => [...] } >> (one C<validate_command>
result per step) or C<< { valid => 0, error => '...' } >>. With more than one
step, errors are prefixed with C<Step N: >.

=cut

sub validate_steps {
    my ( $self, $steps, $opts ) = @_;
    $opts ||= {};

    return { valid => 0, error => 'Command is required' } unless ref $steps eq 'ARRAY' && @$steps;

    my $multiple  = @$steps > 1;
    my $available = $opts->{available_scripts} || $self->get_available_scripts();
    my $max       = Koha::Plugin::Com::OpenFifth::Crontab::Cron::Job->max_steps;
    return { valid => 0, error => "A job can have at most $max steps (got " . scalar(@$steps) . ")" } if @$steps > $max;

    my ( @validations, %used_non_repeatable );
    my $n = 0;
    for my $step (@$steps) {
        $n++;
        my $prefix = $multiple ? "Step $n: " : '';

        return { valid => 0, error => $prefix . 'Command is required' } if !defined $step || ref $step;

        my $validation = $self->validate_command( $step, $available );
        unless ( $validation->{valid} ) {
            return { valid => 1, validations => [] } if $opts->{soft};
            return { valid => 0, error => $prefix . $validation->{error} };
        }

        if ( ( $validation->{policy} || {} )->{non_repeatable} ) {
            my $path = $validation->{script}{path};
            return { valid => 0, error => $prefix . "Script '$validation->{script}{name}' is marked non-repeatable and is already used earlier in this job" }
                if $used_non_repeatable{$path}++;
        }

        my $error = $self->job_policy_error( $validation, $step, $opts->{schedule}, $opts->{job_id}, $opts->{entries} || [], $opts->{soft} );
        return { valid => 0, error => $prefix . $error } if $error;

        push @validations, $validation;
    }

    return { valid => 1, validations => \@validations };
}

=head2 _policy_with_script_declared_required

Union a matched script's admin-configured policy (if any) with any
options the script itself declares required via
C<Koha::Script-E<gt>describe_options> (see C<parse_script_options>).
Unlike C<non_repeatable>/C<allowed_hours>, which stay purely
policy-driven, a script-declared required option is enforced regardless
of whether an admin has configured a policy entry for that script at
all -- it's a floor policy can only add to, matching the union posture
C<required_options> already uses between the server/library policy
tiers.

    my $policy = $self->_policy_with_script_declared_required($matched_script);

Returns undef if there is neither a configured policy nor any
script-declared required options (preserving today's behavior for plain
Getopt::Long scripts with no policy entry).

=cut

sub _policy_with_script_declared_required {
    my ( $self, $matched_script ) = @_;

    my $policy = $matched_script->{policy};

    my @script_required;
    if ( ( $matched_script->{type} // '' ) eq 'perl' ) {
        my $parsed = $self->parse_script_options( $matched_script->{path} );
        @script_required = map { $_->{name} } grep { $_->{required} } @{ $parsed->{options} };
    }

    return $policy unless @script_required;

    my %union = map { $_ => 1 } ( @script_required, @{ $policy->{required_options} || [] } );
    return {
        non_repeatable   => $policy->{non_repeatable} || 0,
        allowed_hours    => $policy->{allowed_hours}  || '',
        required_options => [ sort keys %union ],
    };
}

=head2 _expand_cron_field

Expand a single cron schedule field (e.g. the hour field) into the concrete
set of integer values it matches, within [$min, $max]. Supports '*',
comma-separated lists, ranges ('a-b'), and step syntax ('*/n', 'a-b/n').
Unrecognised tokens are silently skipped.

    my $values = $script->_expand_cron_field( '1-10/2', 0, 23 );

Returns a hashref of { integer => 1 }.

=cut

sub _expand_cron_field {
    my ( $self, $field, $min, $max ) = @_;

    my %values;
    return \%values unless defined $field && length $field;

    for my $part ( split /,/, $field ) {
        my ( $range_part, $step ) = split m{/}, $part, 2;
        $step = ( defined $step && $step =~ /^\d+$/ && $step > 0 ) ? $step : 1;

        my ( $range_min, $range_max );
        if ( $range_part eq '*' ) {
            ( $range_min, $range_max ) = ( $min, $max );
        }
        elsif ( $range_part =~ /^(\d+)-(\d+)$/ ) {
            ( $range_min, $range_max ) = ( $1, $2 );
        }
        elsif ( $range_part =~ /^(\d+)$/ ) {
            ( $range_min, $range_max ) = ( $1, $1 );
        }
        else {
            next;
        }

        for ( my $v = $range_min; $v <= $range_max; $v += $step ) {
            $values{$v} = 1 if $v >= $min && $v <= $max;
        }
    }

    return \%values;
}

=head2 _expand_cron_hour_field

Convenience wrapper around C<_expand_cron_field> fixed to the valid hour
range (0-23).

    my $hours = $script->_expand_cron_hour_field('*/4');

=cut

sub _expand_cron_hour_field {
    my ( $self, $field ) = @_;

    return $self->_expand_cron_field( $field, 0, 23 );
}

=head2 _expand_allowed_hours

Expand an C<allowed_hours> policy spec (comma-separated single hours and/or
inclusive ranges, e.g. '1-5' or '0,12,22-2') into the concrete set of hours
0-23 it permits. A range where the second number is smaller than the first
wraps past midnight (e.g. '22-2' => 22,23,0,1,2).

    my $hours = $script->_expand_allowed_hours('22-2');

Returns a hashref of { integer => 1 }.

=cut

sub _expand_allowed_hours {
    my ( $self, $spec ) = @_;

    my %values;
    return \%values unless defined $spec && $spec =~ /\S/;

    for my $part ( split /,/, $spec ) {
        $part =~ s/^\s+|\s+$//g;

        if ( $part =~ /^(\d+)-(\d+)$/ ) {
            my ( $start, $end ) = ( $1, $2 );
            if ( $start <= $end ) {
                $values{$_} = 1 for $start .. $end;
            }
            else {
                $values{$_} = 1 for ( $start .. 23 );
                $values{$_} = 1 for ( 0 .. $end );
            }
        }
        elsif ( $part =~ /^(\d+)$/ ) {
            $values{$1} = 1;
        }
    }

    return \%values;
}

=head2 _load_policy_source

Parse a YAML script-policy document into a normalized list of policy
entries. Used for both the server-file tier and the library (DB) tier —
both use the same schema.

    my $entries = $script->_load_policy_source($yaml_text);

Returns an arrayref of hashrefs: { path, non_repeatable, allowed_hours }.
Returns an empty arrayref for undef/blank input, or if the document has no
'scripts' array.

=cut

sub _load_policy_source {
    my ( $self, $yaml_text ) = @_;

    return [] unless defined $yaml_text && $yaml_text =~ /\S/;

    my $data = eval { Load($yaml_text) };
    return []
      unless $data
      && ref($data) eq 'HASH'
      && ref( $data->{scripts} ) eq 'ARRAY';

    my @entries;
    for my $raw ( @{ $data->{scripts} } ) {
        next unless ref($raw) eq 'HASH' && defined $raw->{path} && length $raw->{path};

        push @entries,
          {
            path             => $raw->{path},
            non_repeatable   => $raw->{non_repeatable} ? 1 : 0,
            allowed_hours    => $raw->{allowed_hours} || '',
            required_options => $self->_normalize_required_options( $raw->{required_options} ),
          };
    }

    return \@entries;
}

=head2 _normalize_required_options

Normalize a raw required_options value from parsed YAML into a deduped,
sorted arrayref of option names. Anything other than an arrayref (missing
key, wrong type) is treated as an empty list.

    my $names = $script->_normalize_required_options( ['lost', 'lost', 'charge'] );
    # ['charge', 'lost']

=cut

sub _normalize_required_options {
    my ( $self, $raw ) = @_;

    return [] unless ref($raw) eq 'ARRAY';

    my %seen;
    my @names = grep { !$seen{$_}++ } grep { defined && length } @$raw;

    return [ sort @names ];
}

=head2 _intersect_allowed_hours

Combine two allowed_hours specs into the spec of their intersection
(rendered back out as a sorted comma list of hours, not collapsed into
ranges — it only needs to round-trip through C<_expand_allowed_hours>).
An unset spec (empty string) is treated as "no restriction from this tier".

    my $spec = $script->_intersect_allowed_hours( '1-10', '2-4' );  # '2,3,4'

=cut

sub _intersect_allowed_hours {
    my ( $self, $server_spec, $library_spec ) = @_;

    my $server_set  = ( $server_spec  && $server_spec  =~ /\S/ ) ? $self->_expand_allowed_hours($server_spec)  : undef;
    my $library_set = ( $library_spec && $library_spec =~ /\S/ ) ? $self->_expand_allowed_hours($library_spec) : undef;

    return '' unless $server_set || $library_set;
    return join( ',', sort { $a <=> $b } keys %$library_set ) unless $server_set;
    return join( ',', sort { $a <=> $b } keys %$server_set )  unless $library_set;

    my %intersection = map { $_ => 1 } grep { $server_set->{$_} } keys %$library_set;
    return join( ',', sort { $a <=> $b } keys %intersection );
}

=head2 _server_entry_covering

The server policy entry that permits a library policy path, or undef if the
server policy does not cover it. A library path is covered by a server entry
that is the same path, or by a server directory entry that contains it (so a
server policy of C<batch/> lets the library select C<batch/nightly.pl>, or the
narrower directory C<batch/sub/>, but not the other way round). When several
server entries cover it the exact match wins, then the most specific (longest)
directory, so the tightest constraints apply.

    my $server = $script->_server_entry_covering( 'batch/nightly.pl', $server_entries );

=cut

sub _server_entry_covering {
    my ( $self, $library_path, $server_entries ) = @_;

    my ($exact) = grep { $_->{path} eq $library_path } @$server_entries;
    return $exact if $exact;

    ( my $name = $library_path ) =~ s{/+$}{};
    $name =~ s{^.*/}{};

    my @covering = sort { length( $b->{path} ) <=> length( $a->{path} ) }
        grep { $self->_policy_path_matches( $_->{path}, $library_path, $name ) } @$server_entries;

    return $covering[0];
}

=head2 _merge_policy_tiers

Merge server-tier (ceiling) and library-tier policy entries into a single
effective list. If the server tier is empty, the library tier applies
unmodified. Otherwise, only library paths the server tier covers (see
C<_server_entry_covering>) survive, and each
survivor's non_repeatable is the OR of both tiers (library can only turn it
on) and allowed_hours is the intersection of both tiers (library can only
narrow it).

    my $effective = $script->_merge_policy_tiers( $server_entries, $library_entries );

Returns an arrayref of hashrefs: { path, non_repeatable, allowed_hours }.

=cut

sub _merge_policy_tiers {
    my ( $self, $server_entries, $library_entries ) = @_;

    $server_entries  ||= [];
    $library_entries ||= [];

    return $library_entries unless @$server_entries;

    # A server policy with a library tier that hasn't narrowed anything
    # (never configured, or cleared) is simply the server policy: the
    # library tier can only narrow, so "nothing selected" must not turn the
    # ceiling into a free-for-all.
    return $server_entries unless @$library_entries;

    my @effective;
    for my $library (@$library_entries) {
        my $server = $self->_server_entry_covering( $library->{path}, $server_entries );
        next unless $server;    # ceiling excludes this path entirely

        push @effective,
          {
            path             => $library->{path},
            non_repeatable   => ( $server->{non_repeatable} || $library->{non_repeatable} ) ? 1 : 0,
            allowed_hours    => $self->_intersect_allowed_hours( $server->{allowed_hours}, $library->{allowed_hours} ),
            required_options => $self->_union_required_options( $server->{required_options}, $library->{required_options} ),
          };
    }

    return \@effective;
}

=head2 _union_required_options

Combine two required_options lists into their deduped, sorted union. The
library tier can only ever add to what the server tier requires, never
remove from it.

    my $names = $script->_union_required_options( ['lost'], ['charge', 'lost'] );
    # ['charge', 'lost']

=cut

sub _union_required_options {
    my ( $self, $server_list, $library_list ) = @_;

    my %seen;
    my @union = grep { !$seen{$_}++ } ( @{ $server_list || [] }, @{ $library_list || [] } );

    return [ sort @union ];
}

=head2 get_server_policy

Read and parse the server-tier script policy file, if
C<koha_plugin_crontab_script_policy> is configured in koha-conf.xml and
points to a readable file.

    my $entries = $script->get_server_policy();

Returns an arrayref (possibly empty) of hashrefs: { path, non_repeatable,
allowed_hours }.

=cut

sub get_server_policy {
    my ($self) = @_;

    return $self->_load_policy_source( $self->_server_policy_text() );
}

# Raw text of the server-tier policy file, or undef if none is configured
# or it is unreadable.
sub _server_policy_text {
    my ($self) = @_;

    my $file_path = C4::Context->config('koha_plugin_crontab_script_policy');
    return unless $file_path && -f $file_path;

    open my $fh, '<', $file_path or return;
    my $yaml_text = do { local $/; <$fh> };
    close $fh;

    return $yaml_text;
}

=head2 get_library_policy

Read and parse the library-tier (DB, staff-editable) script policy
setting.

    my $entries = $script->get_library_policy();

Returns an arrayref (possibly empty) of hashrefs: { path, non_repeatable,
allowed_hours }.

=cut

sub get_library_policy {
    my ($self) = @_;

    my $plugin = $self->{crontab}->{plugin};
    return [] unless $plugin;

    return $self->_load_policy_source( $plugin->retrieve_data('script_policy') );
}

=head2 get_default_policy_text

Raw text of the default policy document shipped with the plugin
(C<default-policy.yaml>), which holds the default script list seeded on
install. Returns undef if the file cannot be read.

=cut

sub get_default_policy_text {
    my ($self) = @_;

    my $file = dirname(__FILE__) . '/../default-policy.yaml';
    open my $fh, '<', $file or return;
    my $text = do { local $/; <$fh> };
    close $fh;

    return $text;
}

=head2 _policy_path_matches

Whether a policy entry's C<path> covers a script, given the script's path
relative to C<KOHA_CRON_PATH> and its file name:

    $script->_policy_path_matches( 'batch/', 'batch/nightly.pl', 'nightly.pl' );    # true

A path matches a script when it is

=over 4

=item * the script's relative path (C<holds/holds_reminder.pl>),

=item * the script's file name (C<runreport.pl>), or

=item * a directory containing the script, written with or without a
trailing slash (C<batch/> or C<batch>, which covers C<batch/nightly.pl> and
C<batch/sub/other.pl>).

=back

It is deliberately not a plain string prefix: C<cleanup> does not cover
C<cleanup_database.pl>, and C<batch> does not cover C<batch_evil.pl>. A
policy entry is a statement about which scripts may run, so it must name a
script or a directory, not whatever happens to start with the same letters.

=cut

sub _policy_path_matches {
    my ( $self, $pattern, $rel_path, $name ) = @_;

    return 0 unless defined $pattern && length $pattern;

    return 1 if $rel_path eq $pattern || ( defined $name && $name eq $pattern );

    ( my $dir = $pattern ) =~ s{/+$}{};
    return 0 unless length $dir;

    return index( $rel_path, "$dir/" ) == 0 ? 1 : 0;
}

=head2 _effective_policy

The merged, effective script policy — server tier as ceiling/floor, library
tier narrowing within it. See C<_merge_policy_tiers>.

    my $entries = $script->_effective_policy();

=cut

sub _effective_policy {
    my ($self) = @_;

    return $self->_merge_policy_tiers( $self->get_server_policy(), $self->get_library_policy() );
}

=head2 _command_references_script

Best-effort check for whether a crontab entry's command invokes the given
script — matched as a whole path token against either the script's
$KOHA_CRON_PATH-relative form or its raw resolved absolute path. This is a
textual heuristic: it will not catch every possible way an arbitrary
system-managed command could invoke the same script (symlinks, unusual
wrappers, obscured paths).

    my $matches = $script->_command_references_script( $command, $script_hashref );

=cut

sub _command_references_script {
    my ( $self, $command, $script ) = @_;

    return 0 unless defined $command && length $command;

    for my $candidate ( grep { defined && length } ( $script->{relative_path}, $script->{path} ) ) {
        return 1 if $command =~ /(?:^|\s)\Q$candidate\E(?:\s|$)/;
    }

    return 0;
}

=head2 check_non_repeatable

Check whether any OTHER crontab entry (managed or system) already
references the given script.

    my $result = $script->check_non_repeatable( $script_hashref, $all_entries, $exclude_job_id );

$all_entries is the arrayref returned by Cron::Job->get_all_crontab_entries
(each entry has 'command', 'schedule', and an 'id' key present only for
plugin-managed entries). $exclude_job_id, if given, excludes the managed
entry with that crontab-manager-id from the scan (used when updating a job
so it doesn't conflict with itself).

Returns { valid => 1 } or { valid => 0, error => '...' }.

=cut

sub check_non_repeatable {
    my ( $self, $script, $all_entries, $exclude_job_id ) = @_;

    for my $entry (@$all_entries) {
        next if defined $exclude_job_id && defined $entry->{id} && $entry->{id} eq $exclude_job_id;
        next unless $self->_command_references_script( $entry->{command}, $script );

        return {
            valid => 0,
            error => "Script '$script->{name}' is marked non-repeatable and is already scheduled ("
              . $entry->{schedule} . ")",
        };
    }

    return { valid => 1 };
}

=head2 check_allowed_hours

Check that a cron schedule's hour field falls entirely within an
allowed_hours policy spec.

    my $result = $script->check_allowed_hours( '1-5', '0 3 * * *' );

Returns { valid => 1 } or { valid => 0, error => '...' }. A blank/undef
$allowed_hours_spec always passes (no restriction).

=cut

sub check_allowed_hours {
    my ( $self, $allowed_hours_spec, $schedule ) = @_;

    return { valid => 1 } unless $allowed_hours_spec && $allowed_hours_spec =~ /\S/;

    my @fields     = split /\s+/, ( $schedule // '' );
    my $hour_field = $fields[1];

    return { valid => 0, error => "Schedule '$schedule' is missing an hour field" }
      unless defined $hour_field && length $hour_field;

    my $scheduled_hours = $self->_expand_cron_hour_field($hour_field);
    my $allowed_hours    = $self->_expand_allowed_hours($allowed_hours_spec);

    my @disallowed = sort { $a <=> $b } grep { !$allowed_hours->{$_} } keys %$scheduled_hours;

    if (@disallowed) {
        return {
            valid => 0,
            error => "Schedule hour(s) "
              . join( ', ', @disallowed )
              . " are outside the allowed hours ($allowed_hours_spec) for this script",
        };
    }

    return { valid => 1 };
}

=head2 check_required_options

Check that a command supplies a value for every option name listed in a
script's effective required_options policy. Getopt::Long's own spec syntax
cannot express "this flag is mandatory" (only "this flag needs a value if
it's used"), so required-ness is entirely policy-driven — this just
confirms each required flag's token is actually present in the submitted
command.

    my $result = $script->check_required_options( $required_options, $command, $script_path );

$required_options is an arrayref of long option names. $script_path, if
given, is used to resolve each name to its short alias (via
C<parse_script_options>) so a command using the short form also satisfies
the requirement; without it, only long-form tokens are recognised.

Returns { valid => 1 } immediately if $required_options is empty/undef.
Otherwise returns { valid => 1 } or { valid => 0, error => '...' } naming
every missing option at once.

=cut

sub check_required_options {
    my ( $self, $required_options, $command, $script_path ) = @_;

    return { valid => 1 } unless $required_options && @$required_options;

    my @tokens = shellwords( $command // '' );

    my %option_for;
    if ( defined $script_path && length $script_path ) {
        my $parsed = $self->parse_script_options($script_path);
        %option_for = map { $_->{name} => { short_name => $_->{short_name}, negatable => $_->{negatable} } } @{ $parsed->{options} };
    }

    my @missing;
    for my $name (@$required_options) {
        my $option = $option_for{$name} || {};
        my $short = $option->{short_name};
        my $negatable = $option->{negatable};
        my $present = grep {
                 $_ eq "--$name"
              || ( !$negatable && index( $_, "--$name=" ) == 0 )
              || ( $short && ( $_ eq "-$short" || index( $_, "-$short=" ) == 0 ) )
              || ( $negatable && $_ eq "--no-$name" )
        } @tokens;
        push @missing, $name unless $present;
    }

    if (@missing) {
        return {
            valid => 0,
            error => "Required option(s) missing: " . join( ', ', map { "--$_" } @missing ),
        };
    }

    return { valid => 1 };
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
