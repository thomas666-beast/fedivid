package FediVid::Controller::Sessions;
use Mojo::Base 'Mojolicious::Controller', -signatures;
use Mojo::Util qw(b64_encode b64_decode secure_compare);
use Digest::SHA qw(hmac_sha256_hex);
use FediVid::Password qw(check_password dummy_check);
use FediVid::RateLimit qw(check_rate);
use Time::HiRes qw(time);

my $SESSION_TTL = 30 * 24 * 3600;

sub create ($c) {
    my $body = $c->req->json;
    $body = {} unless ref $body eq 'HASH';
    my $username = $body->{username} // '';
    my $password = $body->{password} // '';

    unless (!ref $username && !ref $password && length $username && length $password) {
        return $c->render(json => { error => 'missing_credentials' }, status => 400);
    }
    $username = substr($username, 0, 64);

    unless ($ENV{FEDIVID_RATE_LIMIT_DISABLED}) {
        my $db = $c->pg->db;
        my $ip = $c->tx->remote_address // 'unknown';

        # Limit per IP and per account, so one account can't be attacked
        # from many addresses.
        for my $bucket (["login:$ip", 30, 60], ["login-user:" . lc($username), 10, 300]) {
            my ($allowed, $retry_in) = check_rate($db, @$bucket);
            unless ($allowed) {
                $c->res->headers->header('Retry-After' => $retry_in);
                return $c->render(json => {
                    error       => 'rate_limited',
                    retry_after => $retry_in,
                }, status => 429);
            }
        }
    }

    my $user = $c->pg->db->query(
        'SELECT username, password_hash, disabled_at FROM users WHERE username = ?',
        $username
    )->hash;

    my $ok = $user
        ? check_password($password, $user->{password_hash} // '')
        : dummy_check($password);

    unless ($user && $ok) {
        return $c->render(json => { error => 'invalid_credentials' }, status => 401);
    }

    if ($user->{disabled_at}) {
        return $c->render(json => {
            error   => 'account_disabled',
            message => 'This account has been disabled by an administrator',
        }, status => 403);
    }

    issue($c, $username);
    $c->render(json => { username => $username });
}

sub destroy ($c) {
    _set_cookie_header($c, 'fedivid_session', '', time - 3600);
    $c->render(json => { ok => 1 });
}

sub me ($c) {
    my $username = _current_user($c);
    return $c->render(json => { error => 'unauthenticated' }, status => 401)
        unless $username;

    $c->render(json => { username => $username });
}

# Invalidate every existing session cookie for this user (all devices).
# Call after a password change, then call issue() to keep the current device signed in.
sub revoke_all ($db, $username) {
    $db->query(
        'UPDATE users SET session_version = session_version + 1 WHERE username = ?',
        $username
    );
}

sub _current_user ($c) {
    my $cookie = $c->cookie('fedivid_session');
    return undef unless defined $cookie && length $cookie;

    my $decoded = eval { b64_decode($cookie) };
    return undef unless defined $decoded;

    my ($payload, $sig) = split /\./, $decoded, 2;
    return undef unless defined $payload && defined $sig;

    my $expected = hmac_sha256_hex($payload, _secret($c));
    return undef unless secure_compare($sig, $expected);

    # Cookies issued before session versions existed have two fields: version 0.
    my ($username, $expiry, $version) = split /:/, $payload, 3;
    $version //= 0;
    return undef unless $username && defined $expiry && $expiry =~ /\A\d+\z/;
    return undef unless $version =~ /\A\d+\z/;
    return undef if $expiry < time;

    # Reject if the account was disabled, or its sessions were revoked, since issue.
    my $row = $c->pg->db->query(
        'SELECT disabled_at, session_version FROM users WHERE username = ?', $username
    )->hash;
    return undef if !$row || $row->{disabled_at};
    return undef if ($row->{session_version} // 0) != $version;

    return $username;
}

# Set a fresh session cookie for $username.
sub issue ($c, $username) {
    my $version = $c->pg->db->query(
        'SELECT session_version FROM users WHERE username = ?', $username
    )->array;
    $version = $version ? ($version->[0] // 0) : 0;

    my $expiry  = int(time + $SESSION_TTL);
    my $payload = "$username:$expiry:$version";
    my $sig     = hmac_sha256_hex($payload, _secret($c));
    my $value   = b64_encode("$payload.$sig", '');

    _set_cookie_header($c, 'fedivid_session', $value, $expiry);
}

sub _set_cookie_header ($c, $name, $value, $expires) {
    my $expires_http = _http_date(int $expires);
    my $secure = ($c->config('scheme') // '') eq 'https' ? '; Secure' : '';
    my $header = sprintf(
        '%s=%s; Path=/; Expires=%s; HttpOnly; SameSite=Lax%s',
        $name, $value, $expires_http, $secure,
    );
    $c->res->headers->add('Set-Cookie' => $header);
}

sub _http_date ($epoch) {
    my @t = gmtime($epoch);
    my @dow = qw(Sun Mon Tue Wed Thu Fri Sat);
    my @mon = qw(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec);
    return sprintf('%s, %02d %s %04d %02d:%02d:%02d GMT',
        $dow[$t[6]], $t[3], $mon[$t[4]], $t[5] + 1900,
        $t[2], $t[1], $t[0]);
}

sub _secret ($c) {
    my $s = $c->config('session_secret');
    return $s if defined $s && length $s;

    # A guessable secret would let anyone forge a session cookie.
    die "session_secret is not configured\n"
        if $c->app->mode eq 'production';

    return 'dev-insecure-secret-' . ($c->config('domain') // 'localhost');
}

1;
