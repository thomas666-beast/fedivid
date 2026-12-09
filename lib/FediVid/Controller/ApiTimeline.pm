package FediVid::Controller::ApiTimeline;
use Mojo::Base 'Mojolicious::Controller', -signatures;
use FediVid::Signature qw(verify_request verify_digest);
use FediVid::Auth qw(authenticate_as);
use FediVid::ViewerLikes qw(attach_liked);

my $LOCAL_SELECT = 'SELECT id, username, title, description, activity_id, duration_seconds,
                           width, height, transcode_status, published_at, tags,
                           (SELECT COUNT(*) FROM likes WHERE video_id = videos.id) AS like_count,
                           (SELECT COUNT(*) FROM comments WHERE video_actor = videos.activity_id) AS comment_count,
                           (SELECT avatar_path IS NOT NULL FROM users WHERE username = videos.username) AS has_avatar
                      FROM videos';

my $NOT_DISABLED = 'NOT EXISTS (SELECT 1 FROM users u
                                 WHERE u.username = videos.username
                                   AND u.disabled_at IS NOT NULL)';

sub index ($c) {
    my $username = $c->param('username');
    my $cursor   = $c->param('cursor');
    my $limit    = _limit($c);

    my $db = $c->pg->db;

    my $user = $db->query(
        'SELECT private_key_pem, public_key_pem FROM users WHERE username = ?',
        $username
    )->hash;
    return $c->render(json => { error => 'not_found' }, status => 404)
        unless $user;

    my ($authed, $auth_err) = authenticate_as($c, $user, $username);
    return $c->render(json => {
        error  => 'unauthorized',
        detail => $auth_err,
    }, status => 401) unless $authed;

    my $base = $c->config('base_url');

    my $following = $db->query(
        'SELECT remote_actor FROM following WHERE local_user = ?',
        $username
    )->arrays;

    my (@local_followed, @remote_followed);
    for my $row (@$following) {
        my $actor = $row->[0];
        if ($actor =~ m{\A\Q$base\E/users/([^/]+)\z}) {
            push @local_followed, $1;
        } else {
            push @remote_followed, $actor;
        }
    }

    my @items;

    my $local_usernames = [$username, @local_followed];
    my $ph = join(',', ('?') x @$local_usernames);

    my $sql    = "$LOCAL_SELECT WHERE username IN ($ph) AND $NOT_DISABLED";
    my @params = @$local_usernames;

    my ($lc, @lcp) = _cursor_clause($cursor, 'local');
    if ($lc) { $sql .= " AND $lc"; push @params, @lcp; }

    $sql .= ' ORDER BY published_at DESC, id DESC LIMIT ?';
    push @params, $limit + 1;

    push @items, map { _local_item($_, $base) } @{ $db->query($sql, @params)->hashes };

    if (@remote_followed) {
        my $rp   = join(',', ('?') x @remote_followed);
        my $rsql = _remote_sql("WHERE local_user = ? AND remote_actor IN ($rp)");
        my @rparams = ($username, @remote_followed);

        my ($rc, @rcp) = _cursor_clause($cursor, 'remote');
        if ($rc) { $rsql .= " WHERE $rc"; push @rparams, @rcp; }

        $rsql .= ' ORDER BY published_at DESC, id DESC LIMIT ?';
        push @rparams, $limit + 1;

        push @items, map { _remote_item($_) } @{ $db->query($rsql, @rparams)->hashes };
    }

    _finish($c, $db, \@items, $limit);
}

sub local ($c) {
    my $cursor = $c->param('cursor');
    my $limit  = _limit($c);
    my $tag    = _normalize_tag($c->param('tag'));

    my $db   = $c->pg->db;
    my $base = $c->config('base_url');

    my @wheres = ($NOT_DISABLED);
    my @params;

    if ($tag) {
        push @wheres, '? = ANY(tags)';
        push @params, $tag;
    }

    my ($lc, @lcp) = _cursor_clause($cursor, 'local');
    if ($lc) { push @wheres, $lc; push @params, @lcp; }

    my $sql = "$LOCAL_SELECT WHERE " . join(' AND ', @wheres)
            . ' ORDER BY published_at DESC, id DESC LIMIT ?';
    push @params, $limit + 1;

    my @items = map { _local_item($_, $base) } @{ $db->query($sql, @params)->hashes };

    _finish($c, $db, \@items, $limit);
}

sub federated ($c) {
    my $cursor = $c->param('cursor');
    my $limit  = _limit($c);
    my $tag    = _normalize_tag($c->param('tag'));

    my $db   = $c->pg->db;
    my $base = $c->config('base_url');

    my @lwheres = ($NOT_DISABLED);
    my @lparams;
    my (@rwheres, @rparams);

    if ($tag) {
        push @lwheres, '? = ANY(tags)';
        push @lparams, $tag;
        push @rwheres, '? = ANY(tags)';
        push @rparams, $tag;
    }

    my ($lc, @lcp) = _cursor_clause($cursor, 'local');
    if ($lc) { push @lwheres, $lc; push @lparams, @lcp; }

    my ($rc, @rcp) = _cursor_clause($cursor, 'remote');
    if ($rc) { push @rwheres, $rc; push @rparams, @rcp; }

    my $lsql = "$LOCAL_SELECT WHERE " . join(' AND ', @lwheres)
             . ' ORDER BY published_at DESC, id DESC LIMIT ?';
    push @lparams, $limit + 1;

    my $rsql = _remote_sql('');
    $rsql .= ' WHERE ' . join(' AND ', @rwheres) if @rwheres;
    $rsql .= ' ORDER BY published_at DESC, id DESC LIMIT ?';
    push @rparams, $limit + 1;

    my @items = (
        (map { _local_item($_, $base) } @{ $db->query($lsql, @lparams)->hashes }),
        (map { _remote_item($_) }       @{ $db->query($rsql, @rparams)->hashes }),
    );

    _finish($c, $db, \@items, $limit);
}

sub _limit ($c) {
    my $limit = $c->param('limit') // 50;
    return ($limit =~ /\A\d+\z/ && $limit >= 1 && $limit <= 100) ? $limit + 0 : 50;
}

sub _finish ($c, $db, $items, $limit) {
    my @items = sort {
        ($b->{published_at} // '') cmp ($a->{published_at} // '')
            || $b->{source} cmp $a->{source}
            || $b->{id} <=> $a->{id}
    } @$items;

    my $next_cursor;
    if (@items > $limit) {
        pop @items;
        my $last = $items[-1];
        $next_cursor = "$last->{published_at}|$last->{source}|$last->{id}";
    }

    attach_liked($c, $db, \@items);

    $c->render(json => {
        totalItems  => scalar @items,
        next_cursor => $next_cursor,
        items       => \@items,
    });
}

sub _remote_sql ($inner_where) {
    return qq{
        SELECT id, remote_actor, object_id, title, description,
               video_url, media_type, duration, width, height, published_at, poster_url, tags,
               comment_count, author_icon
          FROM (
              SELECT DISTINCT ON (object_id)
                     id, remote_actor, object_id, title, description,
                     video_url, media_type, duration, width, height,
                     COALESCE(published_at, created_at) AS published_at,
                     poster_url, tags,
                     (SELECT COUNT(*) FROM comments WHERE video_actor = remote_videos.object_id) AS comment_count,
                     (SELECT actor->'icon'->>'url' FROM remote_actors ra WHERE ra.url = remote_videos.remote_actor) AS author_icon
                FROM remote_videos
               $inner_where
               ORDER BY object_id, id
          ) AS unique_remote
    };
}

sub _local_item ($v, $base) {
    my $ready = $v->{transcode_status} eq 'ready';
    return {
        source           => 'local',
        id               => $v->{id} + 0,
        username         => $v->{username},
        title            => $v->{title},
        description      => $v->{description} // '',
        tags             => _tags_array($v->{tags}),
        url              => $v->{activity_id},
        hls_url          => $ready ? "$base/users/$v->{username}/videos/$v->{id}/hls/master.m3u8" : undef,
        poster_url       => $ready ? "$base/users/$v->{username}/videos/$v->{id}/hls/poster.jpg"  : undef,
        duration         => $v->{duration_seconds} ? 0 + $v->{duration_seconds} : undef,
        width            => $v->{width}  ? 0 + $v->{width}  : undef,
        height           => $v->{height} ? 0 + $v->{height} : undef,
        transcode_status => $v->{transcode_status},
        published_at     => $v->{published_at},
        like_count       => $v->{like_count} + 0,
        comment_count    => $v->{comment_count} + 0,
        has_avatar       => $v->{has_avatar} ? 1 : 0,
    };
}

sub _remote_item ($v) {
    return {
        source           => 'remote',
        id               => $v->{id} + 0,
        username         => _short_actor($v->{remote_actor}),
        remote_actor     => $v->{remote_actor},
        title            => $v->{title} // '',
        description      => $v->{description} // '',
        tags             => _tags_array($v->{tags}),
        url              => $v->{video_url},
        hls_url          => undef,
        poster_url       => $v->{poster_url},
        author_icon      => $v->{author_icon},
        duration         => $v->{duration} ? 0 + $v->{duration} : undef,
        width            => $v->{width}    ? 0 + $v->{width}    : undef,
        height           => $v->{height}   ? 0 + $v->{height}   : undef,
        transcode_status => 'ready',
        published_at     => $v->{published_at},
        like_count       => 0,
        comment_count    => ($v->{comment_count} // 0) + 0,
    };
}

sub _tags_array ($raw) {
    return [] unless defined $raw;
    return $raw if ref $raw eq 'ARRAY';
    return [] if $raw eq '{}';
    $raw =~ s/^\{//;
    $raw =~ s/\}$//;
    return [ split /,/, $raw ];
}

sub _short_actor ($actor) {
    return '' unless defined $actor;
    (my $s = $actor) =~ s{\Ahttps?://}{};
    return $s;
}

sub _parse_cursor ($cursor) {
    return () unless defined $cursor && length $cursor;
    my ($t, $src, $id) = split /\|/, $cursor, 3;
    return () unless $t && $src && $src =~ /\A(?:local|remote)\z/ && $id && $id =~ /\A\d+\z/;
    return ($t, $src, $id);
}

sub _cursor_clause ($cursor, $source) {
    my ($t, $csrc, $id) = _parse_cursor($cursor);
    return () unless defined $t;
    return ('(published_at, id) < (?, ?)', $t, $id) if $csrc eq $source;
    return $source eq 'local'
        ? ('published_at <= ?', $t)
        : ('published_at < ?',  $t);
}

sub _normalize_tag ($tag) {
    return undef unless defined $tag && length $tag;
    $tag = lc $tag;
    $tag =~ s/^#//;
    $tag =~ s/[^a-z0-9_\-]//g;
    return length($tag) >= 2 ? $tag : undef;
}

1;
