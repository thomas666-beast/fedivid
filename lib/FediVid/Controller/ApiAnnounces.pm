package FediVid::Controller::ApiAnnounces;
use Mojo::Base 'Mojolicious::Controller', -signatures;
use Mojo::JSON qw(encode_json);
use FediVid::Signature qw(verify_request verify_digest);
use FediVid::Auth qw(authenticate_as);

sub create ($c) {
    my $username = $c->param('username');
    my $db       = $c->pg->db;

    my $user = $db->query(
        'SELECT private_key_pem, public_key_pem FROM users WHERE username = ?',
        $username
    )->hash;
    return $c->render(json => { error => 'not_found' }, status => 404)
        unless $user;

    my ($authed, $auth_err) = authenticate_as($c, $user);
    return $c->render(json => {
        error  => 'unauthorized',
        detail => $auth_err,
    }, status => 401) unless $authed;

    my $body   = $c->req->json // {};
    my $object = $body->{object} // '';
    return $c->render(json => { error => 'missing_object' }, status => 400)
        unless length $object;
    return $c->render(json => { error => 'invalid_object' }, status => 400)
        unless !ref $object && length($object) <= 2048
            && $object =~ m{\Ahttps?://\S+\z};

    my $base = $c->config('base_url');

    my $existing = $db->query(
        'SELECT id FROM announces
          WHERE username = ? AND object_url = ? AND is_remote = FALSE',
        $username, $object
    )->hash;
    return $c->render(json => {
        error  => 'already_announced',
        id     => $existing->{id} + 0,
    }, status => 409) if $existing;

    my $activity_id = "$base/users/$username#announces/" . time . '-' . int(rand(1_000_000));

    my $row = $db->query(
        'INSERT INTO announces
             (username, actor, object_url, activity_id, is_remote)
              VALUES (?, ?, ?, ?, FALSE)
         RETURNING id, created_at',
        $username, "$base/users/$username", $object, $activity_id
    )->hash;

    my $activity = {
        '@context' => 'https://www.w3.org/ns/activitystreams',
        id         => $activity_id,
        type       => 'Announce',
        actor      => "$base/users/$username",
        object     => $object,
        to         => ['https://www.w3.org/ns/activitystreams#Public'],
        published  => _now_iso(),
    };

    _deliver_to_followers($db, $username, $activity);

    $c->render(
        status => 201,
        json   => {
            id         => $row->{id} + 0,
            type       => 'Announce',
            actor      => "$base/users/$username",
            object     => $object,
            created_at => $row->{created_at},
        },
    );
}

sub delete ($c) {
    my $username = $c->param('username');
    my $announce = $c->param('id');
    my $db       = $c->pg->db;

    return $c->render(json => { error => 'not_found' }, status => 404)
        unless defined $announce && $announce =~ /^\d+$/;

    my $user = $db->query(
        'SELECT private_key_pem, public_key_pem FROM users WHERE username = ?',
        $username
    )->hash;
    return $c->render(json => { error => 'not_found' }, status => 404)
        unless $user;

    my ($authed, $auth_err) = authenticate_as($c, $user);
    return $c->render(json => {
        error  => 'unauthorized',
        detail => $auth_err,
    }, status => 401) unless $authed;

    my $row = $db->query(
        'SELECT id, activity_id, object_url FROM announces
          WHERE id = ? AND username = ? AND is_remote = FALSE',
        $announce, $username
    )->hash;
    return $c->render(json => { error => 'not_found' }, status => 404)
        unless $row;

    _undo_announce($c, $db, $username, $row);
    $c->render(json => { ok => 1 });
}

# DELETE /api/users/:username/announces?object=<url>
# Unboost by object URL, so it works for any boost regardless of paging.
sub delete_by_object ($c) {
    my $username = $c->param('username');
    my $db       = $c->pg->db;

    my $user = $db->query(
        'SELECT private_key_pem, public_key_pem FROM users WHERE username = ?',
        $username
    )->hash;
    return $c->render(json => { error => 'not_found' }, status => 404)
        unless $user;

    my ($authed, $auth_err) = authenticate_as($c, $user);
    return $c->render(json => {
        error  => 'unauthorized',
        detail => $auth_err,
    }, status => 401) unless $authed;

    my $object = $c->param('object') // ($c->req->json // {})->{object} // '';
    return $c->render(json => { error => 'missing_object' }, status => 400)
        unless length $object;

    my $row = $db->query(
        'SELECT id, activity_id, object_url FROM announces
          WHERE username = ? AND object_url = ? AND is_remote = FALSE',
        $username, $object
    )->hash;
    return $c->render(json => { error => 'not_found' }, status => 404)
        unless $row;

    _undo_announce($c, $db, $username, $row);
    $c->render(json => { ok => 1 });
}

sub index ($c) {
    my $username = $c->param('username');
    my $db       = $c->pg->db;

    my $exists = $db->query(
        'SELECT 1 FROM users WHERE username = ?', $username
    )->array;
    return $c->render(json => { error => 'not_found' }, status => 404)
        unless $exists;

    my $limit = $c->param('limit') // 100;
    $limit = 100 unless $limit =~ /^\d+$/ && $limit >= 1 && $limit <= 1000;

    my $rows = $db->query(
        'SELECT id, actor, object_url, is_remote, created_at
           FROM announces
          WHERE username = ?
          ORDER BY created_at DESC
          LIMIT ?',
        $username, $limit
    )->hashes;

    $c->render(json => {
        totalItems => scalar @$rows,
        items      => [ map {
            {
                id         => $_->{id} + 0,
                actor      => $_->{actor},
                object     => $_->{object_url},
                is_remote  => $_->{is_remote} ? 1 : 0,
                created_at => $_->{created_at},
            }
        } @$rows ],
    });
}

sub _undo_announce ($c, $db, $username, $row) {
    $db->query('DELETE FROM announces WHERE id = ?', $row->{id});

    my $base = $c->config('base_url');

    my $undo = {
        '@context' => 'https://www.w3.org/ns/activitystreams',
        id         => "$base/users/$username#undos/" . time . '-' . int(rand(1_000_000)),
        type       => 'Undo',
        actor      => "$base/users/$username",
        object     => {
            id     => $row->{activity_id},
            type   => 'Announce',
            actor  => "$base/users/$username",
            object => $row->{object_url},
        },
        to => ['https://www.w3.org/ns/activitystreams#Public'],
    };

    _deliver_to_followers($db, $username, $undo);
}

sub _deliver_to_followers ($db, $username, $activity) {
    my $followers = $db->query(
        'SELECT remote_inbox FROM followers
          WHERE local_user = ? AND accepted = TRUE AND remote_inbox IS NOT NULL',
        $username
    )->arrays;

    require FediVid::DeliveryQueue;
    for my $f (@$followers) {
        FediVid::DeliveryQueue::enqueue($db, $username, $f->[0], $activity);
    }
}

sub _now_iso () {
    require POSIX;
    my @t = gmtime(time);
    return POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', @t);
}

1;
