use Modern::Perl;
use Test::More;
use Template::Parser;

# A "[%" anywhere in page JavaScript (a regex character class such as
# [%A-Z]) starts a Template Toolkit directive and makes the whole page fail
# with a 500. Every template must at least parse.

my $dir = ( $ENV{KOHA_PLUGIN_DIR} || '.' ) . '/Koha/Plugin/Com/OpenFifth/Crontab';
my @templates = glob("$dir/*.tt");
ok( scalar @templates, 'found templates' );

for my $file (@templates) {
    open my $fh, '<', $file or die "$file: $!";
    local $/;
    my $text   = <$fh>;
    my $parser = Template::Parser->new();
    ok( defined $parser->parse($text), "parses: $file" ) or diag( $parser->error );
}

done_testing();
