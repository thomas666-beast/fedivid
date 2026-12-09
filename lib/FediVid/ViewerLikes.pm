package FediVid::ViewerLikes;
use Mojo::Base -strict, -signatures;
use Exporter 'import';
use FediVid::Controller::Sessions;

our @EXPORT_OK = ('attach_liked');

sub attach_liked ($c, $db, $items) {
    $_->{liked} = 0 for @$items;

    my @ids = map { $_->{id} } grep { $_->{source} eq 'local' } @$items;
    return unless @ids;

    my $viewer = eval { FediVid::Controller::Sessions::_current_user($c) } or return;
    my $actor  = $c->config('base_url') . "/users/$viewer";

    my $rows = $db->query(
        'SELECT video_id FROM likes WHERE remote_actor = ? AND video_id = ANY(?::bigint[])',
        $actor, \@ids
    )->arrays;

    my %liked = map { $_->[0] => 1 } @$rows;
    $_->{liked} = 1 for grep { $_->{source} eq 'local' && $liked{ $_->{id} } } @$items;
}

1;
