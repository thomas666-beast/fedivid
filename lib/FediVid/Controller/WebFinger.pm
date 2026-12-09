package FediVid::Controller::WebFinger;
use Mojo::Base 'Mojolicious::Controller', -signatures;
use Mojo::JSON qw(encode_json);

sub show ($c) {
    my $resource = $c->param('resource') // '';
    my $domain   = lc($c->config('domain') // '');
    my $base     = $c->config('base_url') // ($c->config('scheme') . "://$domain");

    return $c->render(json => { error => 'bad_request' }, status => 400)
        unless length $resource;

    my $username;

    if ($resource =~ m{\Aacct:\@?([^@/]+)\@([^@/]+)\z}i) {
        return _not_found($c) unless lc($2) eq $domain;
        $username = $1;
    }
    elsif ($resource =~ m{\A\Q$base\E/users/([^/?#]+)\z}) {
        $username = $1;
    }
    elsif ($resource eq "$base/actor") {
        $username = $domain;
    }
    else {
        return _not_found($c);
    }

    my ($subject, $href);

    if (lc($username) eq $domain) {
        # The instance actor: it signs our outgoing GET requests.
        $subject = "acct:$domain\@$domain";
        $href    = "$base/actor";
    }
    else {
        my $user = $c->pg->db->query(
            'SELECT username FROM users
              WHERE lower(username) = lower(?) AND disabled_at IS NULL',
            $username
        )->hash;
        return _not_found($c) unless $user;

        $subject = "acct:$user->{username}\@$domain";
        $href    = "$base/users/$user->{username}";
    }

    $c->res->headers->content_type('application/jrd+json');
    $c->res->headers->header('Access-Control-Allow-Origin' => '*');
    $c->render(data => encode_json({
        subject => $subject,
        links   => [
            {
                rel  => 'self',
                type => 'application/activity+json',
                href => $href,
            },
        ],
    }));
}

sub _not_found ($c) {
    $c->render(json => { error => 'not_found' }, status => 404);
}

1;
