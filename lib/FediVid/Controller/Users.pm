package FediVid::Controller::Users;
use Mojo::Base 'Mojolicious::Controller', -signatures;
use Mojo::JSON qw(encode_json);
use Mojo::Util qw(trim secure_compare);
use Crypt::OpenSSL::RSA;
use FediVid::Password qw(hash_password);
use FediVid::RateLimit qw(check_rate);

# Names that look official or collide with instance paths. Only the admin token may create them.
my %RESERVED = map { $_ => 1 } qw(
    admin administrator root system support moderator mod staff help info
    abuse security postmaster webmaster actor api inbox outbox instance
    fedivid everyone nobody null
);

sub create ($c) {
    my $body = $c->req->json;
    $body = {} unless ref $body eq 'HASH';

    my $username = $body->{username};
    my $password = $body->{password} // '';

    return $c->render(json => { error => 'invalid_request' }, status => 400)
        if ref $username || ref $password;

    $username = trim($username // '');

    unless ($username =~ m{\A[a-z0-9_]{3,30}\z}) {
        return $c->render(json => {
            error   => 'invalid_username',
            message => '3-30 characters: lowercase, digits, underscore',
        }, status => 400);
    }

    if (length($password) > 256) {
        return $c->render(json => {
            error   => 'password_too_long',
            message => 'Password must be at most 256 characters',
        }, status => 400);
    }

    # Authorize: admin token OR open signup path
    my $configured = $c->config('admin_secret') // '';
    my $provided   = $c->req->headers->header('X-Admin-Token') // '';
    my $is_admin   = length($configured) && length($provided)
                  && secure_compare($provided, $configured);

    unless ($is_admin) {
        # 1. Is signup open at all?
        unless ($c->config('allow_signup')) {
            return $c->render(json => { error => 'signup_disabled' }, status => 403);
        }

        # 2. Password meets minimum requirements
        unless (length($password) >= 8) {
            return $c->render(json => {
                error   => 'weak_password',
                message => 'Password must be at least 8 characters',
            }, status => 400);
        }

        # 3. Reserved names
        if ($RESERVED{$username}) {
            return $c->render(json => { error => 'username_taken' }, status => 409);
        }

        # 4. Rate limit
        unless ($ENV{FEDIVID_RATE_LIMIT_DISABLED}) {
            my $ip = $c->tx->remote_address // 'unknown';
            my ($ok, $retry) = check_rate($c->pg->db, "signup:$ip", 5, 3600);
            unless ($ok) {
                $c->res->headers->header('Retry-After' => $retry);
                return $c->render(json => {
                    error       => 'rate_limited',
                    retry_after => $retry,
                }, status => 429);
            }
        }
    }
    elsif (length($password) && length($password) < 8) {
        return $c->render(json => {
            error   => 'weak_password',
            message => 'Password must be at least 8 characters',
        }, status => 400);
    }

    my $db = $c->pg->db;

    # Cheap check first: key generation is slow and blocks this worker.
    my $taken = $db->query(
        'SELECT 1 FROM users WHERE lower(username) = lower(?)', $username
    )->array;
    return $c->render(json => { error => 'username_taken' }, status => 409)
        if $taken;

    # Generate RSA key pair
    my $rsa = Crypt::OpenSSL::RSA->generate_key(2048);
    my $private_pem = $rsa->get_private_key_string();
    my $public_pem  = $rsa->get_public_key_x509_string();

    # Password hash is optional: the admin path can create users without one
    my $hash = length($password) ? hash_password($password) : undef;

    my $row = eval {
        $db->query(
            'INSERT INTO users (username, private_key_pem, public_key_pem, password_hash)
             VALUES (?, ?, ?, ?)
             RETURNING id, username, created_at',
            $username, $private_pem, $public_pem, $hash
        )->hash;
    };

    unless ($row) {
        my $err = $@ // '';
        # Lost a race with another signup for the same name.
        return $c->render(json => { error => 'username_taken' }, status => 409)
            if $err =~ /duplicate key|unique constraint/i;

        $c->app->log->error("user creation failed: $err");
        return $c->render(json => { error => 'server_error' }, status => 500);
    }

    my $base = $c->config('base_url');

    $c->res->headers->content_type('application/activity+json');
    $c->render(
        status => 201,
        data   => encode_json({
            '@context'        => 'https://www.w3.org/ns/activitystreams',
            id                => "$base/users/$username",
            type              => 'Person',
            preferredUsername => $username,
            published         => $row->{created_at},
        }),
    );
}

1;
