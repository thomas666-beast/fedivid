package FediVid::Controller::Passwords;
use Mojo::Base 'Mojolicious::Controller', -signatures;
use FediVid::Password qw(hash_password check_password);
use FediVid::RateLimit qw(check_rate);
use FediVid::Controller::Sessions;

sub update ($c) {
    my $username = $c->param('username');
    my $db       = $c->pg->db;

    # Must be signed in as the account being changed.
    my $session_user = FediVid::Controller::Sessions::_current_user($c);
    return $c->render(json => { error => 'unauthorized' }, status => 401)
        unless $session_user;
    return $c->render(json => { error => 'forbidden' }, status => 403)
        unless $session_user eq $username;

    my $body = $c->req->json;
    $body = {} unless ref $body eq 'HASH';
    my $current = $body->{current_password};
    my $new     = $body->{new_password};

    return $c->render(json => { error => 'missing_fields' }, status => 400)
        unless defined $current && defined $new
            && !ref $current && !ref $new
            && length $current && length $new;

    return $c->render(json => {
        error   => 'weak_password',
        message => 'Password must be at least 8 characters',
    }, status => 400) if length($new) < 8;

    return $c->render(json => {
        error   => 'password_too_long',
        message => 'Password must be at most 256 characters',
    }, status => 400) if length($new) > 256;

    # Someone holding a stolen session must not be able to guess the old password freely.
    unless ($ENV{FEDIVID_RATE_LIMIT_DISABLED}) {
        my ($ok, $retry) = check_rate($db, "password:$username", 5, 900);
        unless ($ok) {
            $c->res->headers->header('Retry-After' => $retry);
            return $c->render(json => {
                error       => 'rate_limited',
                retry_after => $retry,
            }, status => 429);
        }
    }

    my $user = $db->query(
        'SELECT password_hash FROM users WHERE username = ?', $username
    )->hash;

    # 403, not 401: the frontend may treat 401 as "logged out".
    return $c->render(json => { error => 'wrong_password' }, status => 403)
        unless $user && check_password($current, $user->{password_hash} // '');

    $db->query(
        'UPDATE users SET password_hash = ? WHERE username = ?',
        hash_password($new), $username
    );

    # Sign out every other device, keep this one signed in.
    FediVid::Controller::Sessions::revoke_all($db, $username);
    FediVid::Controller::Sessions::issue($c, $username);

    $c->render(json => { ok => 1 });
}

1;
