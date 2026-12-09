package FediVid::ActivityHandler;
use Mojo::Base -strict, -signatures;
use Mojo::JSON qw(decode_json);
use Mojo::Util qw(html_unescape);
use POSIX ();
use FediVid::Delivery;

# Any handler error becomes a logged rejection instead of a 500, so remote
# servers don't retry the same broken activity.
sub handle ($ua, $db, $config, $username, $activity, $local_priv, $local_key_id, $opts = {}) {
    my @r = eval {
        _dispatch($ua, $db, $config, $username, $activity, $local_priv, $local_key_id, $opts);
    };
    return (0, "handler error: $@") if $@;
    return @r;
}

sub _dispatch ($ua, $db, $config, $username, $activity, $local_priv, $local_key_id, $opts) {
    my $type = $activity->{type} // '';
    return _handle_follow($ua, $db, $config, $username, $activity, $local_priv, $local_key_id)
        if $type eq 'Follow';
    return _handle_undo($db, $username, $activity)
        if $type eq 'Undo';
    return _handle_like($db, $config, $username, $activity)
        if $type eq 'Like';
    return _handle_accept($db, $config, $username, $activity)
        if $type eq 'Accept';
    return _handle_reject($db, $config, $username, $activity)
        if $type eq 'Reject';
    return _handle_create($db, $config, $username, $activity, $opts)
        if $type eq 'Create';
    return _handle_delete($db, $activity)
        if $type eq 'Delete';
    return _handle_announce($db, $activity)
        if $type eq 'Announce';
    return _handle_update($db, $activity)
        if $type eq 'Update';

    return (1, undef);
}

# ---------------------------------------------------------------- helpers

sub _authority ($url) {
    return undef unless defined $url && !ref $url;
    return lc($1) if $url =~ m{\Ahttps?://([^/?#]+)}i;
    return undef;
}

# Objects may only be created/changed/deleted by an actor on the same server.
sub _same_host ($x, $y) {
    my ($hx, $hy) = (_authority($x), _authority($y));
    return defined $hx && defined $hy && $hx eq $hy;
}

sub _http_url ($u) {
    return undef unless defined $u && !ref $u;
    return $u =~ m{\Ahttps?://\S+\z}i ? $u : undef;
}

# Remote text is untrusted: cap its length before it reaches the database.
sub _clip ($s, $max) {
    return '' unless defined $s && !ref $s;
    return length($s) > $max ? substr($s, 0, $max) : $s;
}

# A small positive integer, or undef for anything else.
sub _num ($n) {
    return undef unless defined $n && !ref $n && $n =~ /\A\d{1,9}\z/;
    my $v = 0 + $n;
    return $v > 0 ? $v : undef;
}

sub _html_to_text ($html) {
    return '' unless defined $html && !ref $html;
    my $t = $html;
    $t =~ s{<br\s*/?>}{\n}gi;
    $t =~ s{</p>\s*<p[^>]*>}{\n\n}gi;
    $t =~ s/<[^>]+>//g;
    $t = html_unescape($t);
    $t =~ s/\A\s+//;
    $t =~ s/\s+\z//;
    return $t;
}

# "PT1H2M3S" or plain seconds -> seconds (undef when unknown/zero).
sub _duration ($d) {
    return undef unless defined $d && !ref $d && length $d;
    return ($d > 0 ? 0 + $d : undef) if $d =~ /\A\d+(?:\.\d+)?\z/;
    my ($h, $m, $s) = $d =~ /\APT(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?\z/;
    my $total = ($h // 0) * 3600 + ($m // 0) * 60 + ($s // 0);
    return $total > 0 ? $total : undef;
}

sub _timestamp ($v) {
    return $v if defined $v && !ref $v && $v =~ /\A\d{4}-\d\d-\d\d[T ]\d\d:\d\d/;
    return POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime(time));
}

# Pick a playable file from a Video object's `url` (string, Link, or list of
# Links as PeerTube sends). Prefers mp4-style files up to 1080p, then HLS.
sub _pick_media ($object) {
    my $u = $object->{url};
    my @links = ref $u eq 'ARRAY' ? @$u : defined $u ? ($u) : ();

    my (@video, $hls, $any);
    for my $l (@links) {
        my $is_hash = ref $l eq 'HASH';
        my $href = _http_url($is_hash ? $l->{href} : $l);
        next unless $href;
        my $mt = $is_hash ? ($l->{mediaType} // '') : '';
        my $entry = {
            url    => $href,
            type   => $mt,
            width  => $is_hash ? $l->{width}  : undef,
            height => $is_hash ? $l->{height} : undef,
        };
        if    ($mt =~ m{\Avideo/}i)   { push @video, $entry }
        elsif ($mt =~ m{mpegurl}i)    { $hls //= $entry }
        elsif ($mt !~ m{\Atext/html}i) { $any //= $entry }
    }

    if (@video) {
        my @sorted = sort { ($b->{height} // 0) <=> ($a->{height} // 0) } @video;
        my ($pick) = grep { ($_->{height} // 0) <= 1080 } @sorted;
        return $pick // $sorted[-1];
    }
    return $hls if $hls;
    return $any if $any;
    return {};
}

sub _pick_icon ($icon) {
    my @i = ref $icon eq 'ARRAY' ? @$icon : defined $icon ? ($icon) : ();
    my ($best) = sort { ($b->{width} // 0) <=> ($a->{width} // 0) }
                 grep { ref $_ eq 'HASH' } @i;
    if ($best) {
        my $u = ref $best->{url} eq 'HASH' ? $best->{url}{href} : $best->{url};
        return _http_url($u);
    }
    for my $x (@i) {
        next if ref $x;
        my $u = _http_url($x);
        return $u if $u;
    }
    return undef;
}

sub _strip_fragment ($url) {
    (my $u = $url) =~ s/#.*\z//;
    return $u;
}

# ----------------------------------------------------------------- Follow

sub _handle_follow ($ua, $db, $config, $username, $activity, $local_priv, $local_key_id) {
    my $actor = $activity->{actor};
    return (0, 'Follow has no actor') unless $actor;
    return (0, 'Follow actor is not a string') if ref $actor;

    my $object = $activity->{object};
    return (0, 'Follow has no object') unless $object;

    my $object_url = ref $object eq 'HASH' ? $object->{id} : $object;
    return (0, 'Follow object has no id') unless $object_url;

    my $base     = $config->{scheme} . '://' . $config->{domain};
    my $expected = "$base/users/$username";
    return (0, 'Follow object does not match local user')
        unless $object_url eq $expected;

    my $remote_inbox;

    my $cached = $db->query(
        'SELECT actor FROM remote_actors WHERE url = ?',
        _strip_fragment($actor)
    )->hash;
    if ($cached) {
        my $doc = decode_json($cached->{actor});
        $remote_inbox = $doc->{inbox};
    }

    if (!$remote_inbox) {
        require FediVid::RemoteActor;
        my ($doc, $err) = FediVid::RemoteActor::fetch($ua, $db, $actor);
        if ($doc && $doc->{inbox}) {
            $remote_inbox = $doc->{inbox};
        }
    }

    # The inbox comes from a remote document: keep it only if it is a plain URL.
    $remote_inbox = _http_url($remote_inbox);

    my $ins = $db->query(
        'INSERT INTO followers (local_user, remote_actor, remote_inbox)
              VALUES (?, ?, ?)
         ON CONFLICT (local_user, remote_actor) DO NOTHING',
        $username, $actor, $remote_inbox
    );

    # Notify only for a genuinely new follower, not on retries.
    if ($ins->rows) {
        require FediVid::Notifications;
        FediVid::Notifications::notify(
            $db, $username, 'follow', $actor, undef, undef
        );
    }

    return (1, undef) unless $remote_inbox;
    return (1, undef) unless $local_priv && $local_key_id;

    my $accept = {
        '@context' => 'https://www.w3.org/ns/activitystreams',
        id         => "$base/users/$username#accepts/" . time . '-' . int(rand(1_000_000)),
        type       => 'Accept',
        actor      => "$base/users/$username",
        to         => [$actor],
        object     => $activity,
    };

    require FediVid::DeliveryQueue;
    FediVid::DeliveryQueue::enqueue($db, $username, $remote_inbox, $accept);

    $db->query(
        'UPDATE followers SET accepted = TRUE
          WHERE local_user = ? AND remote_actor = ?',
        $username, $actor
    );

    return (1, undef);
}

sub _handle_accept ($db, $config, $username, $activity) {
    my $object = $activity->{object};
    return (1, undef) unless defined $object;
    return (1, undef) if ref $object && ref $object ne 'HASH';
    return (1, undef) if ref $object && ($object->{type} // '') ne 'Follow';

    my $actor = $activity->{actor};
    return (0, 'Accept has no actor') unless $actor;
    return (0, 'Accept actor is not a string') if ref $actor;

    my $object_id = ref $object ? $object->{id} : $object;
    return (1, undef) unless $object_id;

    my $base   = $config->{scheme} . '://' . $config->{domain};
    my $expect = "$base/users/$username#follows/";
    return (1, undef) unless index($object_id, $expect) == 0;

    $db->query(
        'UPDATE following SET accepted = TRUE
          WHERE local_user = ? AND remote_actor = ? AND activity_id = ?',
        $username, $actor, $object_id
    );

    return (1, undef);
}

# The remote server refused our follow: drop the pending request.
sub _handle_reject ($db, $config, $username, $activity) {
    my $object = $activity->{object};
    return (1, undef) unless defined $object;
    return (1, undef) if ref $object && ref $object ne 'HASH';

    my $actor = $activity->{actor};
    return (0, 'Reject has no actor') unless $actor && !ref $actor;

    my $object_id = ref $object ? $object->{id} : $object;
    return (1, undef) unless $object_id;

    my $base   = $config->{scheme} . '://' . $config->{domain};
    my $expect = "$base/users/$username#follows/";
    return (1, undef) unless index($object_id, $expect) == 0;

    $db->query(
        'DELETE FROM following
          WHERE local_user = ? AND remote_actor = ? AND activity_id = ?',
        $username, $actor, $object_id
    );

    return (1, undef);
}

# ------------------------------------------------------------------- Undo

sub _handle_undo ($db, $username, $activity) {
    my $object = $activity->{object};
    return (1, undef) unless ref $object eq 'HASH';

    my $type = $object->{type} // '';
    return _undo_follow($db, $username, $activity)   if $type eq 'Follow';
    return _undo_like($db, $username, $activity)     if $type eq 'Like';
    return _undo_announce($db, $username, $activity) if $type eq 'Announce';

    return (1, undef);
}

sub _undo_follow ($db, $username, $activity) {
    my $object = $activity->{object};
    my $actor  = $activity->{actor} // $object->{actor};
    return (0, 'Undo Follow has no actor') unless $actor && !ref $actor;

    $db->query(
        'DELETE FROM followers WHERE local_user = ? AND remote_actor = ?',
        $username, $actor
    );

    return (1, undef);
}

sub _undo_like ($db, $username, $activity) {
    my $object = $activity->{object};
    my $actor  = $activity->{actor} // $object->{actor};
    return (0, 'Undo Like has no actor') unless $actor && !ref $actor;

    my $target = ref $object->{object} eq 'HASH'
        ? $object->{object}{id}
        : $object->{object};
    $target //= $object->{id};

    return (0, 'Undo Like object has no target') unless $target;

    my $video = _find_video($db, $username, $target);
    return (1, undef) unless $video;

    $db->query(
        'DELETE FROM likes WHERE video_id = ? AND remote_actor = ?',
        $video->{id}, $actor
    );

    return (1, undef);
}

sub _undo_announce ($db, $username, $activity) {
    my $object = $activity->{object};
    my $actor  = $activity->{actor} // $object->{actor};
    return (0, 'Undo Announce has no actor') unless $actor && !ref $actor;

    my $activity_id = $object->{id};
    return (0, 'Undo Announce has no id') unless $activity_id;

    # Only the announcing actor can undo, and only remote announce rows.
    $db->query(
        'DELETE FROM announces
          WHERE username = ? AND activity_id = ? AND actor = ? AND is_remote = TRUE',
        $username, $activity_id, $actor
    );

    return (1, undef);
}

# ------------------------------------------------------------------- Like

sub _handle_like ($db, $config, $username, $activity) {
    my $actor = $activity->{actor};
    return (0, 'Like has no actor') unless $actor;
    return (0, 'Like actor is not a string') if ref $actor;

    my $object = $activity->{object};
    return (0, 'Like has no object') unless $object;

    my $object_url = ref $object eq 'HASH' ? $object->{id} : $object;
    return (0, 'Like object has no id') unless $object_url;

    my $video = _find_video($db, $username, $object_url);
    return (1, undef) unless $video;

    my $ins = $db->query(
        'INSERT INTO likes (video_id, remote_actor, activity_id)
              VALUES (?, ?, ?)
         ON CONFLICT (video_id, remote_actor) DO NOTHING',
        $video->{id}, $actor, $activity->{id} // _fallback_activity_id($activity)
    );

    if ($ins->rows) {
        require FediVid::Notifications;
        FediVid::Notifications::notify(
            $db, $username, 'like', $actor, $video->{id}, $object_url
        );
    }

    return (1, undef);
}

sub _find_video ($db, $username, $object_url) {
    return undef unless defined $object_url && !ref $object_url;

    my $video = $db->query(
        'SELECT id, activity_id FROM videos
          WHERE username = ? AND activity_id = ?',
        $username, $object_url
    )->hash;
    return $video if $video;

    my ($path) = $object_url =~ m{/videos/([^/?#]+)};
    return undef unless $path;

    # Escape LIKE wildcards: $path comes from a remote server.
    (my $esc = $path) =~ s/([\\%_])/\\$1/g;

    return $db->query(
        q{SELECT id, activity_id FROM videos
           WHERE username = ? AND activity_id LIKE ? ESCAPE '\'},
        $username, "%/$esc"
    )->hash;
}

sub _fallback_activity_id ($activity) {
    my $actor  = $activity->{actor}  // '';
    my $object = ref $activity->{object} eq 'HASH'
        ? $activity->{object}{id}
        : $activity->{object};
    # Deterministic, so retries collapse onto the same activity_id.
    require Digest::SHA;
    my $h = Digest::SHA::sha256_hex("like\x00$actor\x00" . ($object // ''));
    return "urn:fedivid:like:$h";
}

# --------------------------------------------------------------- Announce

sub _handle_announce ($db, $activity) {
    my $actor = $activity->{actor};
    return (1, undef) unless $actor && !ref $actor;

    my $object = $activity->{object};
    my $object_url = ref $object eq 'HASH' ? $object->{id} : $object;
    return (1, undef) unless $object_url && !ref $object_url;

    # Only real, reasonably sized URLs are stored.
    return (1, undef) unless _http_url($object_url) && length($object_url) <= 2048;
    return (1, undef) if length($actor) > 2048;

    my $activity_id = $activity->{id};
    return (1, undef) unless $activity_id && !ref $activity_id && length($activity_id) <= 2048;

    my $rows = $db->query(
        'SELECT local_user FROM followers
          WHERE remote_actor = ? AND accepted = TRUE',
        $actor
    )->arrays;

    my %targets;
    $targets{$_->[0]} = 1 for @$rows;

    my $also = $db->query(
        'SELECT local_user FROM following WHERE remote_actor = ?',
        $actor
    )->arrays;
    $targets{$_->[0]} = 1 for @$also;

    return (1, undef) unless %targets;

    for my $local_user (keys %targets) {
        my $ins = $db->query(
            'INSERT INTO announces
                 (username, actor, object_url, activity_id, is_remote)
                  VALUES (?, ?, ?, ?, TRUE)
             ON CONFLICT (activity_id) DO NOTHING',
            $local_user, $actor, $object_url, $activity_id
        );

        next unless $ins->rows;

        require FediVid::Notifications;
        FediVid::Notifications::notify(
            $db, $local_user, 'announce', $actor, undef, $object_url
        );
    }

    return (1, undef);
}

# ----------------------------------------------------------------- Create

sub _handle_create ($db, $config, $username, $activity, $opts = {}) {
    my $object = $activity->{object};
    return (1, undef) unless ref $object eq 'HASH';

    my $otype = $object->{type} // '';
    return _handle_create_video($db, $username, $activity, $opts) if $otype eq 'Video';
    return _handle_create_note($db, $config, $username, $activity) if $otype eq 'Note';

    return (1, undef);
}

sub _handle_create_note ($db, $config, $username, $activity) {
    my $actor  = $activity->{actor};
    my $object = $activity->{object};

    return (0, 'Create Note has no actor') unless $actor && !ref $actor;
    return (0, 'Create Note has no object') unless ref $object eq 'HASH';

    my $note_id = $object->{id};
    return (1, undef) unless $note_id && !ref $note_id;
    return (1, undef) unless _same_host($actor, $note_id);

    if ($object->{inReplyTo}) {
        return _handle_create_comment($db, $config, $activity);
    }

    my $note_to = $object->{to} // $activity->{to} // [];
    $note_to = [$note_to] unless ref $note_to eq 'ARRAY';

    my $base            = $config->{scheme} . '://' . $config->{domain};
    my $recipient_actor = "$base/users/$username";

    # Direct message: the inbox owner must be an addressed recipient.
    return (1, undef)
        unless grep { defined $_ && !ref $_ && $_ eq $recipient_actor } @$note_to;

    my $body = _clip(_html_to_text($object->{content}), 5000);
    return (1, undef) unless length $body;

    my $ins = $db->query(
        'INSERT INTO messages
             (sender_actor, recipient_actor, body, activity_id, is_remote)
              VALUES (?, ?, ?, ?, TRUE)
         ON CONFLICT (activity_id) DO NOTHING',
        $actor, $recipient_actor, $body, $note_id
    );

    # Direct messages are shown by the Messages icon (realtime + unread
    # count), not the bell, so no notification row is created here.
    return (1, undef);
}

sub _handle_create_comment ($db, $config, $activity) {
    my $actor  = $activity->{actor};
    my $object = $activity->{object};

    my $in_reply_to = $object->{inReplyTo};
    my $video_actor = ref $in_reply_to eq 'HASH' ? $in_reply_to->{id} : $in_reply_to;
    return (1, undef) unless $video_actor && !ref $video_actor;

    my $video = $db->query(
        'SELECT id, username FROM videos WHERE activity_id = ?',
        $video_actor
    )->hash;
    return (1, undef) unless $video;

    my $body = _clip(_html_to_text($object->{content}), 5000);
    return (1, undef) unless length $body;

    my $note_id = $object->{id};
    return (1, undef) unless $note_id;

    my $ins = $db->query(
        'INSERT INTO comments
             (video_id, video_actor, author_actor, body, activity_id, is_remote)
              VALUES (?, ?, ?, ?, ?, TRUE)
         ON CONFLICT (activity_id) DO NOTHING',
        $video->{id}, $video_actor, $actor, $body, $note_id
    );

    if ($ins->rows) {
        require FediVid::Notifications;
        FediVid::Notifications::notify(
            $db, $video->{username}, 'comment', $actor, $video->{id}, $video_actor
        );
    }

    return (1, undef);
}

sub _handle_create_video ($db, $username, $activity, $opts = {}) {
    my $actor  = $activity->{actor};
    my $object = $activity->{object};

    return (1, undef) unless $actor && !ref $actor;
    return (1, undef) unless ref $object eq 'HASH';
    return (1, undef) unless ($object->{type} // '') eq 'Video';

    my $object_id = $object->{id};
    return (1, undef) unless $object_id && !ref $object_id;
    return (1, undef) unless _same_host($actor, $object_id);

    my $rows = $db->query(
        'SELECT local_user FROM followers
          WHERE remote_actor = ? AND accepted = TRUE',
        $actor
    )->arrays;

    my $also = $db->query(
        'SELECT local_user FROM following WHERE remote_actor = ?',
        $actor
    )->arrays;

    my %targets;
    $targets{$_->[0]} = 1 for @$rows, @$also;

    return (1, undef) unless %targets;

    my $media = _pick_media($object);
    my $url   = $media->{url} // _http_url($object_id);
    return (1, undef) unless $url;

    my $title       = _clip($object->{name}, 200);
    my $description = _clip(_html_to_text($object->{summary}), 5000);
    my $media_type  = $media->{type} || $object->{mediaType} || 'video/mp4';
    $media_type = 'video/mp4' if ref $media_type || length($media_type) > 100;

    my $duration = _duration($object->{duration});
    if (defined $duration) {
        $duration = int($duration);
        $duration = undef if $duration < 1 || $duration > 1_000_000;
    }

    my $width     = _num($object->{width})  // _num($media->{width});
    my $height    = _num($object->{height}) // _num($media->{height});
    my $published = _timestamp($object->{published} // $activity->{published});
    my $poster_url = _pick_icon($object->{icon});

    my @tags;
    if (ref $object->{tag} eq 'ARRAY') {
        for my $t (@{ $object->{tag} }) {
            next unless ref $t eq 'HASH';
            next unless ($t->{type} // '') eq 'Hashtag';
            my $name = $t->{name} // '';
            $name =~ s/^#//;
            $name = lc $name;
            $name =~ s/[^a-z0-9_\-]//g;
            push @tags, $name if length($name) >= 2 && length($name) <= 30;
        }
    }

    for my $local_user (keys %targets) {
        my $ins = $db->query(
            'INSERT INTO remote_videos
                 (local_user, remote_actor, object_id, title, description,
                  video_url, media_type, duration, width, height, published_at, poster_url, tags)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
             ON CONFLICT (local_user, object_id) DO NOTHING',
            $local_user, $actor, $object_id,
            $title, $description, $url, $media_type,
            $duration, $width, $height, $published,
            $poster_url,
            '{' . join(',', @tags) . '}',
        );

        next unless $ins->rows;
        next if $opts->{skip_notifications};

        my $rv = $db->query(
            'SELECT id FROM remote_videos WHERE local_user = ? AND object_id = ?',
            $local_user, $object_id
        )->hash;

        require FediVid::Notifications;
        FediVid::Notifications::notify(
            $db, $local_user, 'create', $actor, $object_id, $url,
            $rv ? $rv->{id} : undef
        );
    }

    return (1, undef);
}

# ----------------------------------------------------------------- Delete

sub _handle_delete ($db, $activity) {
    my $actor = $activity->{actor};
    return (0, 'Delete has no actor') unless $actor;
    return (0, 'Delete actor is not a string') if ref $actor;

    my $object = $activity->{object};
    return (0, 'Delete has no object') unless $object;

    my $object_url = ref $object eq 'HASH' ? $object->{id} : $object;
    return (0, 'Delete object has no id') unless $object_url && !ref $object_url;

    return _purge_actor($db, $actor) if $object_url eq $actor;

    # Deleting a single object: only its own server may do so.
    return (1, undef) unless _same_host($actor, $object_url);

    $db->query('DELETE FROM remote_videos WHERE object_id = ?', $object_url);

    # Comments and messages can only be removed by the actor who wrote them.
    $db->query(
        'DELETE FROM comments
          WHERE activity_id = ? AND author_actor = ? AND is_remote = TRUE',
        $object_url, $actor
    );

    $db->query(
        'UPDATE messages
            SET hidden_by_sender = TRUE, hidden_by_recipient = TRUE
          WHERE activity_id = ? AND sender_actor = ? AND is_remote = TRUE',
        $object_url, $actor
    );

    return (1, undef);
}

# A remote user deleted their account: remove every trace of them.
# The remote_actors cache entry is kept on purpose (see key-verification
# notes in RemoteActor.pm); it expires on its own.
sub _purge_actor ($db, $actor) {
    $db->query('DELETE FROM followers WHERE remote_actor = ?', $actor);
    $db->query('DELETE FROM following WHERE remote_actor = ?', $actor);
    $db->query('DELETE FROM remote_videos WHERE remote_actor = ?', $actor);

    $db->query(
        'UPDATE messages
            SET hidden_by_sender = TRUE, hidden_by_recipient = TRUE
          WHERE sender_actor = ? OR recipient_actor = ?',
        $actor, $actor
    );

    $db->query('DELETE FROM comments WHERE author_actor = ?', $actor);
    $db->query('DELETE FROM likes WHERE remote_actor = ?', $actor);
    $db->query(
        'DELETE FROM announces WHERE actor = ? AND is_remote = TRUE',
        $actor
    );
    $db->query('DELETE FROM notifications WHERE actor = ?', $actor);

    return (1, undef);
}

# ----------------------------------------------------------------- Update

sub _handle_update ($db, $activity) {
    my $actor  = $activity->{actor};
    my $object = $activity->{object};

    return (1, undef) unless $actor && !ref $actor;
    return (1, undef) unless ref $object eq 'HASH';
    return (1, undef) unless ($object->{type} // '') eq 'Video';

    my $object_id = $object->{id};
    return (1, undef) unless $object_id && !ref $object_id;
    return (1, undef) unless _same_host($actor, $object_id);

    my $title       = _clip($object->{name}, 200);
    my $description = _clip(_html_to_text($object->{summary}), 5000);

    $db->query(
        'UPDATE remote_videos
            SET title = ?, description = ?
          WHERE object_id = ?',
        $title, $description, $object_id
    );

    return (1, undef);
}

1;
