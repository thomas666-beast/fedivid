package FediVid::Controller::ApiComments;
use Mojo::Base 'Mojolicious::Controller', -signatures;
use Mojo::JSON qw(encode_json);
use Mojo::Util qw(trim xml_escape);
use FediVid::Signature qw(verify_request verify_digest);

use constant PUBLIC => 'https://www.w3.org/ns/activitystreams#Public';

sub index ($c) {
    my $owner_username = $c->param('username');
    my $video_id       = $c->param('id');
    my $db             = $c->pg->db;

    return $c->render(json => { error => 'not_found' }, status => 404)
        unless _is_id($video_id);

    my $video = $db->query(
        'SELECT id, activity_id FROM videos WHERE id = ? AND username = ?',
        $video_id, $owner_username
    )->hash;
    return $c->render(json => { error => 'not_found' }, status => 404)
        unless $video;

    my $base = $c->config('base_url');

    my $rows = $db->query(
        'SELECT id, author_actor, body, is_remote, created_at
           FROM comments
          WHERE video_actor = ?
          ORDER BY created_at ASC
          LIMIT 500',
        $video->{activity_id}
    )->hashes;

    $c->render(json => {
        totalItems => scalar @$rows,
        items      => [ map { _render_comment($_, $base) } @$rows ],
    });
}

sub create ($c) {
    my $owner_username = $c->param('username');
    my $video_id       = $c->param('id');
    my $db             = $c->pg->db;

    return $c->render(json => { error => 'not_found' }, status => 404)
        unless _is_id($video_id);

    my $session_user = eval {
        require FediVid::Controller::Sessions;
        FediVid::Controller::Sessions::_current_user($c);
    };
    return $c->render(json => { error => 'unauthorized' }, status => 401)
        unless $session_user;

    return unless _rate_ok($c, $db, $session_user);

    my $user = $db->query(
        'SELECT private_key_pem FROM users WHERE username = ?', $session_user
    )->hash;
    return $c->render(json => { error => 'unauthorized' }, status => 401)
        unless $user;

    my $video = $db->query(
        'SELECT id, activity_id FROM videos WHERE id = ? AND username = ?',
        $video_id, $owner_username
    )->hash;
    return $c->render(json => { error => 'not_found' }, status => 404)
        unless $video;

    my $body = $c->req->json // {};
    my $text = trim($body->{body} // '');
    return $c->render(json => { error => 'empty_body' }, status => 400)
        unless length $text;
    return $c->render(json => { error => 'too_long' }, status => 400)
        if length($text) > 2000;

    my $base         = $c->config('base_url');
    my $author_actor = "$base/users/$session_user";
    my $activity_id  = "$base/users/$session_user#comments/" . time . '-' . int(rand(1_000_000));
    my $note_id      = "$activity_id#object";

    my $row = $db->query(
        'INSERT INTO comments
             (video_id, video_actor, author_actor, body, activity_id, is_remote)
              VALUES (?, ?, ?, ?, ?, FALSE)
         RETURNING id, created_at',
        $video->{id}, $video->{activity_id}, $author_actor,
        $text, $note_id
    )->hash;

    $row->{author_actor} = $author_actor;
    $row->{body}         = $text;
    $row->{is_remote}    = 0;

    # Deliver to the video owner when the video is not hosted here.
    my $video_actor = $video->{activity_id};
    if ($video_actor !~ m{\A\Q$base\E/users/}) {
        my ($owner, $inbox) = _remote_inbox($c, $db, $video_actor, undef);
        if ($inbox) {
            require FediVid::DeliveryQueue;
            FediVid::DeliveryQueue::enqueue(
                $db, $session_user, $inbox,
                _create_activity($author_actor, $activity_id, $note_id,
                                 $text, $video_actor, $owner)
            );
        }
    }

    $c->res->headers->content_type('application/json');
    $c->render(
        status => 201,
        data   => encode_json(_render_comment($row, $base)),
    );
}

sub delete ($c) {
    my $owner_username = $c->param('username');
    my $video_id       = $c->param('id');
    my $comment_id     = $c->param('comment_id');
    my $db             = $c->pg->db;

    return $c->render(json => { error => 'not_found' }, status => 404)
        unless _is_id($video_id) && _is_id($comment_id);

    my $session_user = eval {
        require FediVid::Controller::Sessions;
        FediVid::Controller::Sessions::_current_user($c);
    };
    return $c->render(json => { error => 'unauthorized' }, status => 401)
        unless $session_user;

    my $video = $db->query(
        'SELECT id, activity_id FROM videos WHERE id = ? AND username = ?',
        $video_id, $owner_username
    )->hash;
    return $c->render(json => { error => 'not_found' }, status => 404)
        unless $video;

    my $base         = $c->config('base_url');
    my $author_actor = "$base/users/$session_user";

    my $row = $db->query(
        'SELECT id, author_actor, is_remote, activity_id FROM comments
          WHERE id = ? AND video_id = ?',
        $comment_id, $video->{id}
    )->hash;
    return $c->render(json => { error => 'not_found' }, status => 404)
        unless $row;

    # The comment's author may delete it; so may the owner of the video.
    my $is_author = !$row->{is_remote} && $row->{author_actor} eq $author_actor;
    my $is_owner  = $session_user eq $owner_username;
    return $c->render(json => { error => 'forbidden' }, status => 403)
        unless $is_author || $is_owner;

    $db->query('DELETE FROM comments WHERE id = ?', $row->{id});

    # If the video lives on another server, tell it to remove the comment too.
    if ($is_author && $video->{activity_id} !~ m{\A\Q$base\E/users/}) {
        _federate_delete($c, $db, $session_user, $author_actor,
                         $row->{activity_id}, $video->{activity_id}, undef);
    }

    $c->render(json => { ok => 1 });
}

sub delete_remote ($c) {
    my $video_id   = $c->param('id');
    my $comment_id = $c->param('comment_id');
    my $db         = $c->pg->db;

    return $c->render(json => { error => 'not_found' }, status => 404)
        unless _is_id($video_id) && _is_id($comment_id);

    my $session_user = eval {
        require FediVid::Controller::Sessions;
        FediVid::Controller::Sessions::_current_user($c);
    };
    return $c->render(json => { error => 'unauthorized' }, status => 401)
        unless $session_user;

    my $video = $db->query(
        'SELECT id, object_id, remote_actor FROM remote_videos WHERE id = ?',
        $video_id
    )->hash;
    return $c->render(json => { error => 'not_found' }, status => 404)
        unless $video;

    my $base         = $c->config('base_url');
    my $author_actor = "$base/users/$session_user";

    my $row = $db->query(
        'SELECT id, author_actor, is_remote, video_actor, activity_id
           FROM comments
          WHERE id = ? AND video_actor = ?',
        $comment_id, $video->{object_id}
    )->hash;
    return $c->render(json => { error => 'not_found' }, status => 404)
        unless $row;

    return $c->render(json => { error => 'forbidden' }, status => 403)
        unless !$row->{is_remote} && $row->{author_actor} eq $author_actor;

    $db->query('DELETE FROM comments WHERE id = ?', $row->{id});

    _federate_delete($c, $db, $session_user, $author_actor,
                     $row->{activity_id}, $video->{object_id},
                     $video->{remote_actor});

    $c->render(json => { ok => 1 });
}

sub create_remote ($c) {
    my $video_id = $c->param('id');

    return $c->render(json => { error => 'not_found' }, status => 404)
        unless _is_id($video_id);

    my $db = $c->pg->db;

    my $session_user = eval {
        require FediVid::Controller::Sessions;
        FediVid::Controller::Sessions::_current_user($c);
    };
    return $c->render(json => { error => 'unauthorized' }, status => 401)
        unless $session_user;

    return unless _rate_ok($c, $db, $session_user);

    my $user = $db->query(
        'SELECT private_key_pem FROM users WHERE username = ?', $session_user
    )->hash;
    return $c->render(json => { error => 'unauthorized' }, status => 401)
        unless $user;

    my $video = $db->query(
        'SELECT id, remote_actor, object_id FROM remote_videos WHERE id = ?',
        $video_id
    )->hash;
    return $c->render(json => { error => 'not_found' }, status => 404)
        unless $video;

    my $body = $c->req->json // {};
    my $text = trim($body->{body} // '');
    return $c->render(json => { error => 'empty_body' }, status => 400)
        unless length $text;
    return $c->render(json => { error => 'too_long' }, status => 400)
        if length($text) > 2000;

    my $base         = $c->config('base_url');
    my $author_actor = "$base/users/$session_user";
    my $activity_id  = "$base/users/$session_user#comments/" . time . '-' . int(rand(1_000_000));
    my $note_id      = "$activity_id#object";

    my $row = $db->query(
        'INSERT INTO comments
             (video_id, video_actor, author_actor, body, activity_id, is_remote)
              VALUES (NULL, ?, ?, ?, ?, FALSE)
         RETURNING id, created_at',
        $video->{object_id}, $author_actor, $text, $note_id
    )->hash;

    $row->{author_actor} = $author_actor;
    $row->{body}         = $text;
    $row->{is_remote}    = 0;

    my ($owner, $inbox) = _remote_inbox(
        $c, $db, $video->{object_id}, $video->{remote_actor}
    );
    if ($inbox) {
        require FediVid::DeliveryQueue;
        FediVid::DeliveryQueue::enqueue(
            $db, $session_user, $inbox,
            _create_activity($author_actor, $activity_id, $note_id,
                             $text, $video->{object_id}, $owner)
        );
    }

    $c->res->headers->content_type('application/json');
    $c->render(
        status => 201,
        data   => encode_json(_render_comment($row, $base)),
    );
}

sub list_remote ($c) {
    my $video_id = $c->param('id');

    return $c->render(json => { error => 'not_found' }, status => 404)
        unless _is_id($video_id);

    my $db = $c->pg->db;

    my $video = $db->query(
        'SELECT object_id FROM remote_videos WHERE id = ?',
        $video_id
    )->hash;
    return $c->render(json => { error => 'not_found' }, status => 404)
        unless $video;

    my $base = $c->config('base_url');

    my $rows = $db->query(
        'SELECT id, author_actor, body, is_remote, created_at
           FROM comments
          WHERE video_actor = ?
          ORDER BY created_at ASC
          LIMIT 500',
        $video->{object_id}
    )->hashes;

    $c->render(json => {
        totalItems => scalar @$rows,
        items      => [ map { _render_comment($_, $base) } @$rows ],
    });
}

sub _is_id ($v) { return defined $v && $v =~ /\A\d+\z/ ? 1 : 0 }

# At most 20 comments per minute per user. Renders a 429 and returns false when exceeded.
sub _rate_ok ($c, $db, $user) {
    require FediVid::RateLimit;
    my ($ok, $retry) = FediVid::RateLimit::check_rate($db, "comment:$user", 20, 60);
    return 1 if $ok;
    $c->res->headers->header('Retry-After' => $retry);
    $c->render(json => { error => 'rate_limited', retry_after => $retry }, status => 429);
    return 0;
}

# Find the owner's actor URL and inbox. Prefer the actor stored with the
# video (works for PeerTube /accounts/ and /video-channels/ too), then fall
# back to the /users/<name> pattern.
sub _remote_inbox ($c, $db, $object_url, $known_actor) {
    my $actor = $known_actor;
    ($actor) = $object_url =~ m{\A(https?://[^/]+/users/[^/]+)}
        unless defined $actor && length $actor;
    return unless $actor;

    my ($doc) = eval {
        require FediVid::RemoteActor;
        FediVid::RemoteActor::fetch($c->ua, $db, $actor)
    };
    return unless $doc && $doc->{inbox};
    return ($actor, $doc->{inbox});
}

# Comment text is plain; remote servers treat `content` as HTML.
sub _html ($text) {
    return '<p>' . join('<br>', map { xml_escape($_) } split /\n/, $text) . '</p>';
}

sub _create_activity ($author, $activity_id, $note_id, $text, $in_reply_to, $owner) {
    my $now = _now_iso();
    return {
        '@context' => 'https://www.w3.org/ns/activitystreams',
        id         => $activity_id,
        type       => 'Create',
        actor      => $author,
        published  => $now,
        to         => [PUBLIC],
        cc         => [$owner],
        object     => {
            id           => $note_id,
            type         => 'Note',
            attributedTo => $author,
            inReplyTo    => $in_reply_to,
            content      => _html($text),
            published    => $now,
            to           => [PUBLIC],
            cc           => [$owner],
        },
    };
}

# Tell the remote video owner that a comment was removed.
sub _federate_delete ($c, $db, $session_user, $author, $note_id, $object_url, $known_actor) {
    return unless defined $note_id && length $note_id;

    my ($owner, $inbox) = _remote_inbox($c, $db, $object_url, $known_actor);
    return unless $inbox;

    my $base = $c->config('base_url');
    my $activity = {
        '@context' => 'https://www.w3.org/ns/activitystreams',
        id         => "$base/users/$session_user#deletes/" . time . '-' . int(rand(1_000_000)),
        type       => 'Delete',
        actor      => $author,
        to         => [PUBLIC],
        cc         => [$owner],
        object     => { id => $note_id, type => 'Tombstone' },
    };

    require FediVid::DeliveryQueue;
    FediVid::DeliveryQueue::enqueue($db, $session_user, $inbox, $activity);
}

sub _render_comment ($row, $base) {
    my $author = $row->{author_actor};
    my $display_author;
    if ($author =~ m{\A\Q$base\E/users/([^/]+)\z}) {
        $display_author = $1;
    } else {
        (my $short = $author) =~ s{\Ahttps?://}{};
        $display_author = '@' . $short;
    }
    return {
        id         => $row->{id} + 0,
        username   => $display_author,
        body       => $row->{body},
        is_remote  => $row->{is_remote} ? 1 : 0,
        created_at => $row->{created_at},
    };
}

sub _now_iso () {
    require POSIX;
    my @t = gmtime(time);
    return POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', @t);
}

1;
