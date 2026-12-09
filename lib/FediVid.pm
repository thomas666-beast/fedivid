package FediVid;
use Mojo::Base 'Mojolicious', -signatures;
use Mojo::Pg;
use Mojo::JSON qw(decode_json);
use Scalar::Util qw(refaddr);

sub startup ($self) {
    # ---- Config ----
    $self->plugin('JSONConfig' => {
        file => $self->home->rel_file('config/fedivid.json'),
    });

    # Only show detailed error pages while developing.
    $self->config(show_exceptions => $self->mode eq 'development' ? 1 : 0);

    my $c = $self->config;
    $c->{allow_signup}   = ($ENV{FEDIVID_ALLOW_SIGNUP} =~ /\A(?:1|true|yes|on)\z/i ? 1 : 0)
                                                        if defined $ENV{FEDIVID_ALLOW_SIGNUP};
    $c->{scheme}         = $ENV{FEDIVID_SCHEME}         if $ENV{FEDIVID_SCHEME};
    $c->{domain}         = $ENV{FEDIVID_DOMAIN}         if $ENV{FEDIVID_DOMAIN};
    $c->{base_url}       = $ENV{FEDIVID_BASE_URL}       if $ENV{FEDIVID_BASE_URL};
    $c->{redis_url}      = $ENV{FEDIVID_REDIS_URL}      if $ENV{FEDIVID_REDIS_URL};
    $c->{database_url}   = $ENV{FEDIVID_DATABASE_URL}   if $ENV{FEDIVID_DATABASE_URL};
    $c->{upload_dir}     = $ENV{FEDIVID_UPLOAD_DIR}     if $ENV{FEDIVID_UPLOAD_DIR};
    $c->{session_secret} = $ENV{FEDIVID_SESSION_SECRET} if $ENV{FEDIVID_SESSION_SECRET};
    $c->{admin_secret}   = $ENV{FEDIVID_ADMIN_SECRET}   if $ENV{FEDIVID_ADMIN_SECRET};

    $c->{instance_name}        = $ENV{FEDIVID_INSTANCE_NAME}        if $ENV{FEDIVID_INSTANCE_NAME};
    $c->{instance_description} = $ENV{FEDIVID_INSTANCE_DESCRIPTION} if $ENV{FEDIVID_INSTANCE_DESCRIPTION};
    $c->{listen}               = $ENV{FEDIVID_LISTEN}               if $ENV{FEDIVID_LISTEN};

    $c->{instance_contact} = $ENV{FEDIVID_INSTANCE_CONTACT} if $ENV{FEDIVID_INSTANCE_CONTACT};
    $c->{instance_banner}  = $ENV{FEDIVID_INSTANCE_BANNER}  if $ENV{FEDIVID_INSTANCE_BANNER};
    $c->{instance_rules}   = $ENV{FEDIVID_INSTANCE_RULES}   if $ENV{FEDIVID_INSTANCE_RULES};

    # Fail fast instead of running with a guessable session secret.
    if ($self->mode eq 'production' && !length($c->{session_secret} // '')) {
        die "session_secret (FEDIVID_SESSION_SECRET) must be set in production\n";
    }

    # Sign Mojolicious session cookies with our secret, not the default one.
    $self->secrets([$c->{session_secret}]) if length($c->{session_secret} // '');

    $self->config(hypnotoad => {
        listen  => [$c->{listen} // 'http://127.0.0.1:3000'],
        workers => 4,
        pid_file => $ENV{FEDIVID_PID_FILE} // '/srv/fedivid/hypnotoad.pid',
        heartbeat_timeout => 30,
        proxy => 1,
    });

    # Derive base_url if not set explicitly
    $c->{base_url} //= $c->{scheme} . '://' . $c->{domain};

    # Cookies: HTTPS-only when the site is served over HTTPS, and not sent cross-site.
    $self->sessions->secure(1) if ($c->{base_url} // '') =~ m{\Ahttps://}i;
    $self->sessions->samesite('Lax');

    # Outbound HTTP: identify ourselves, don't hang on slow servers, cap response size.
    $self->ua->transactor->name('FediVid/0.1 (+' . $c->{base_url} . ')');
    $self->ua->connect_timeout(5)->request_timeout(20);
    $self->ua->max_response_size(5 * 1024 * 1024);

    # ---- Instance actor key ----
    # Created on first start in config/. The public half is published at /actor;
    # the private half signs our GET requests so servers that require signed
    # fetches (Mastodon authorized fetch, GoToSocial) will answer us.
    require FediVid::InstanceKey;
    require FediVid::RemoteActor;
    my ($instance_priv, $instance_pub) =
        FediVid::InstanceKey::load($self->home->rel_file('config')->to_string);
    $c->{instance_public_key_pem} = $instance_pub;
    FediVid::RemoteActor::set_signer("$c->{base_url}/actor#main-key", $instance_priv);

    # ---- Upload size limit ----
    $self->max_request_size(500 * 1024 * 1024);   # 500 MiB

    # ---- Database ----
    my $pg = Mojo::Pg->new($c->{database_url});
    $self->helper(pg => sub { $pg });

    if ($self->mode eq 'development') {
        $pg->migrations
           ->from_file($self->home->rel_file('migrations.sql'))
           ->migrate;
    }

    # ---- Static frontend ----
    push @{ $self->static->paths }, $self->home->rel_file('frontend/dist');

    # ---- Routes ----
    my $r = $self->routes;

    my $ws = _setup_realtime($pg, $c->{base_url});
    $r->websocket('/api/ws')->to(cb => $ws);
    $r->websocket('/api/ws/messages')->to(cb => $ws);

    _routes_health($r);
    _routes_federation($r);
    _routes_sessions($r);
    _routes_users($r);
    _routes_videos($r);
    _routes_comments($r);
    _routes_following($r);
    _routes_announces($r);
    _routes_messages($r);
    _routes_notifications($r);
    _routes_search($r);
    _routes_admin($r);
    _routes_feeds($r);
    _routes_api_fallback($r);
    _routes_spa($r);
}

# ---- Route groups ----

sub _routes_health ($r) {
    $r->get('/health')->to(cb => sub ($c) {
        $c->render(json => {
            status  => 'ok',
            service => $c->config('service_name'),
            mode    => $c->app->mode,
            domain  => $c->config('domain'),
        });
    });

    $r->get('/api/instance')->to('api_instance#show');
    $r->get('/api/instance/about')->to('api_instance#about');
    $r->get('/actor')->to('api_instance#actor');
}

sub _routes_federation ($r) {
    # ActivityPub surface: served as JSON, no SPA fallback
    $r->get('/.well-known/webfinger')->to('web_finger#show');

    $r->get('/users/:username')->to('actor#show');
    $r->get('/users/:username/outbox')->to('actor#outbox');
    $r->post('/users/:username/inbox')->to('actor#inbox');

    $r->get('/users/:username/followers')->to('actor#followers');
    $r->get('/users/:username/following')->to('actor#following');
}

sub _routes_sessions ($r) {
    $r->post('/api/sessions')->to('sessions#create');
    $r->delete('/api/sessions')->to('sessions#destroy');
    $r->get('/api/sessions/me')->to('sessions#me');
}

sub _routes_users ($r) {
    $r->post('/api/users')->to('users#create');
    $r->post('/api/users/:username/password')->to('passwords#update');
    $r->get('/api/users/:username/profile')->to('api_profile#show');
    $r->get('/api/users/:username/followers')->to('api_profile#followers');
    $r->delete('/api/users/:username')->to('api_settings#delete_account');

    $r->get('/api/remote-actors/*handle')->to('api_remote_actors#show');

    $r->post('/api/users/:username/avatar')->to('api_avatar#upload');
    $r->delete('/api/users/:username/avatar')->to('api_avatar#delete');
    $r->get('/users/:username/avatar')->to('api_avatar#show');
}

sub _routes_videos ($r) {
    # Public listing
    $r->get('/api/users/:username/videos')->to('api_videos#index');

    # Single video + actions
    $r->get('/api/users/:username/videos/:id')->to('api_videos#show');
    $r->post('/api/users/:username/videos/:id/like')->to('api_videos#like');
    $r->delete('/api/users/:username/videos/:id/like')->to('api_videos#like');
    $r->get('/api/users/:username/videos/:id/like')->to('api_videos#like_status');
    $r->patch('/api/users/:username/videos/:id')->to('api_video_edit#update');

    # Timeline (auth required)
    $r->get('/api/users/:username/timeline')->to('api_timeline#index');

    # Upload + serve (specific HLS route before the catch-all file route)
    $r->post('/users/:username/videos')->to('videos#create');
    $r->get('/users/:username/videos/:id/hls/*file')->to('videos#hls');
    $r->get('/users/:username/videos/*filename')->to('videos#show');

    $r->get('/api/timeline/local')->to('api_timeline#local');
    $r->get('/api/timeline/federated')->to('api_timeline#federated');

    $r->delete('/api/users/:username/videos/:id')->to('api_video_edit#delete');

    $r->get('/api/remote-videos/:id')->to('api_remote_videos#show');

    $r->get('/remote-posters/:id.jpg')->to('api_remote_videos#poster');
}

sub _routes_comments ($r) {
    $r->get('/api/users/:username/videos/:id/comments')->to('api_comments#index');
    $r->post('/api/users/:username/videos/:id/comments')->to('api_comments#create');
    $r->delete('/api/users/:username/videos/:id/comments/:comment_id')->to('api_comments#delete');

    $r->get('/api/remote-videos/:id/comments')->to('api_comments#list_remote');
    $r->post('/api/remote-videos/:id/comments')->to('api_comments#create_remote');
    $r->delete('/api/remote-videos/:id/comments/:comment_id')->to('api_comments#delete_remote');
}

sub _routes_following ($r) {
    $r->get('/api/users/:username/following')->to('following#index');
    $r->post('/api/users/:username/following')->to('following#create');
    $r->delete('/api/users/:username/following')->to('following#remove');
}

sub _routes_announces ($r) {
    $r->get('/api/users/:username/announces')->to('api_announces#index');
    $r->post('/api/users/:username/announces')->to('api_announces#create');
    $r->delete('/api/users/:username/announces/:id')->to('api_announces#delete');
    $r->delete('/api/users/:username/announces')->to('api_announces#delete_by_object');
}

sub _routes_messages ($r) {
    $r->post('/api/messages')->to('api_messages#send');
    $r->get('/api/messages/inbox')->to('api_messages#inbox');
    $r->get('/api/messages/thread/:username')->to('api_messages#thread');
    $r->post('/api/messages/thread/:username/read')->to('api_messages#thread_read');
    $r->get('/api/messages/conversations')->to('api_messages#conversations');

    $r->delete('/api/messages/thread/:username')->to('api_messages#delete_thread');
    $r->delete('/api/messages/:id')->to('api_messages#delete_message');
}

sub _routes_notifications ($r) {
    $r->get('/api/users/:username/notifications')->to('api_notifications#index');
    $r->post('/api/users/:username/notifications/seen')->to('api_notifications#seen');
}

sub _routes_search ($r) {
    $r->get('/api/search')->to('api_search#index');
}

sub _routes_admin ($r) {
    $r->get('/api/admin/users')->to('api_admin#users');
    $r->get('/api/admin/health')->to('api_admin#health');
    $r->delete('/api/admin/users/:username')->to('api_admin#delete_user');

    $r->get('/api/admin/tables')->to('api_admin#tables');
    $r->get('/api/admin/table/:name')->to('api_admin#table');
    $r->get('/api/admin/workers')->to('api_admin#workers');

    $r->post('/api/admin/users/:username/disable')->to('api_admin#disable_user');
    $r->post('/api/admin/users/:username/enable')->to('api_admin#enable_user');

    $r->get('/api/admin/failures')->to('api_admin#failures');
    $r->get('/api/admin/failure-rows')->to('api_admin#failure_rows');
}

sub _routes_feeds ($r) {
    $r->get('/feed.xml')->to('feed#instance');
    $r->get('/users/:username/feed.xml')->to('feed#user');
}

sub _routes_api_fallback ($r) {
    # Unknown /api/* paths get a JSON 404 instead of the SPA's index.html.
    $r->any('/api/*rest')->to(cb => sub ($c) {
        $c->render(json => { error => 'not_found' }, status => 404);
    });
}

sub _routes_spa ($r) {
    $r->any('/*whatever' => { whatever => '' } => sub ($c) {
        my $path = $c->param('whatever') // '';

        if (length $path && $path !~ /\.\./) {
            my $file = $c->app->home->rel_file("frontend/dist/$path");
            if (-f $file->to_string) {
                return $c->reply->static($path);
            }
        }

        # Never cache index.html: Vite changes the asset hash on every build
        $c->res->headers->header('Cache-Control' => 'no-cache, no-store, must-revalidate');
        $c->res->headers->header('Pragma' => 'no-cache');
        $c->res->headers->header('Expires' => '0');

        $c->reply->static('index.html');
    });
}

sub _setup_realtime ($pg, $base) {
    my %clients;   # username => { addr => controller }, per worker process

    # Origins allowed to open the socket: this site, plus any listed in
    # FEDIVID_WS_ALLOWED_ORIGINS (comma separated), e.g. a dev server.
    my %allowed_origin = map { $_ => 1 }
        $base, grep { length } map { s/^\s+|\s+$//gr } split /,/, ($ENV{FEDIVID_WS_ALLOWED_ORIGINS} // '');

    my $push = sub ($user, $payload) {
        for my $c (values %{ $clients{$user} // {} }) {
            $c->send({json => $payload});
        }
    };

    my $pubsub = $pg->pubsub;   # one shared LISTEN connection per process

    $pubsub->listen(messages => sub ($ps, $payload) {
        my $id = eval { decode_json($payload)->{id} } or return;
        $pg->db->query(
            'SELECT id, sender_actor, recipient_actor, body, created_at
               FROM messages WHERE id = ?', $id,
            sub ($db, $err, $res) {
                return if $err;
                my $m = $res->hash or return;
                return unless $m->{recipient_actor} =~ m{\A\Q$base\E/users/([^/]+)\z};
                my $to = $1;

                my $sender = $m->{sender_actor};
                if ($sender =~ m{\A\Q$base\E/users/([^/]+)\z}) { $sender = $1 }
                else { (my $s = $sender) =~ s{\Ahttps?://}{}; $sender = '@' . $s }

                $push->($to, {
                    type => 'message', id => $m->{id} + 0, sender => $sender,
                    body => $m->{body}, created_at => $m->{created_at},
                });
            },
        );
    });

    $pubsub->listen(video_status => sub ($ps, $payload) {
        my $d = eval { decode_json($payload) } or return;
        $push->($d->{username}, {
            type => 'video.status', video_id => $d->{video_id} + 0,
            username => $d->{username}, transcode_status => $d->{transcode_status},
        });
    });

    $pubsub->listen(notifications => sub ($ps, $payload) {
        my $d = eval { decode_json($payload) } or return;
        $push->($d->{username}, { type => 'notification', id => $d->{id} + 0 });
    });

    return sub ($c) {
        # Browsers always send Origin on WebSocket handshakes; refuse other sites.
        my $origin = $c->req->headers->origin;
        if (defined $origin && length $origin && !$allowed_origin{$origin}) {
            $c->finish(4403, 'forbidden');
            return;
        }

        my $username = eval {
            require FediVid::Controller::Sessions;
            FediVid::Controller::Sessions::_current_user($c);
        };
        unless ($username) { $c->finish(4401, 'unauthorized'); return }

        # At most 10 open sockets per user per worker.
        if (keys %{ $clients{$username} // {} } >= 10) {
            $c->finish(4429, 'too many connections');
            return;
        }

        $c->inactivity_timeout(120);
        my $key = refaddr($c);
        $clients{$username}{$key} = $c;

        $c->on(json => sub ($c, $data) {
            $c->send({json => {type => 'pong'}})
                if ref $data eq 'HASH' && ($data->{type} // '') eq 'ping';
        });
        $c->on(finish => sub {
            delete $clients{$username}{$key};
            delete $clients{$username} unless %{ $clients{$username} };
        });

        $c->send({json => {type => 'hello', username => $username}});
    };
}

1;
