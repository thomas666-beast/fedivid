package FediVid::RemoteActor;
use Mojo::Base -strict, -signatures;
use Mojo::JSON qw(encode_json decode_json);
use FediVid::URLGuard qw(check_url);

my $TTL         = 24 * 3600;
my $REFRESH_AGE = 300;           # with refresh => 1, entries older than this are refetched
my $MAX_BYTES   = 1_048_576;     # actor documents are small

# Identity used to sign our outgoing GET requests (the instance actor), so that
# servers requiring signed fetches will answer. Set once at startup.
my ($SIGNER_KEY_ID, $SIGNER_PEM);

sub set_signer ($key_id, $private_pem) {
    ($SIGNER_KEY_ID, $SIGNER_PEM) = ($key_id, $private_pem);
}

sub fetch ($ua, $db, $key_id, %opts) {
    (my $actor_url = $key_id) =~ s/#.*\z//;

    my $max_age = $opts{refresh} ? $REFRESH_AGE : $TTL;

    # --- Cache first ---
    my $cached = $db->query(
        q{SELECT actor, public_key, fetched_at
            FROM remote_actors
           WHERE url = ?
             AND fetched_at > NOW() - make_interval(secs => ?)},
        $actor_url, $max_age
    )->hash;

    if ($cached) {
        my $actor = decode_json($cached->{actor});

        my $cached_id = $actor->{id} // '';
        (my $cached_id_clean = $cached_id) =~ s/#.*\z//;
        if ($cached_id_clean ne $actor_url) {
            # Poisoned cache entry: drop it and re-fetch.
            $db->query('DELETE FROM remote_actors WHERE url = ?', $actor_url);
        } else {
            return ({
                %$actor,
                publicKey => {
                    %{ $actor->{publicKey} // {} },
                    publicKeyPem => $cached->{public_key},
                },
            }, undef);
        }
    }

    # --- URL guard only on the network path ---
    my $allow_insecure = $ENV{FEDIVID_ALLOW_INSECURE_FETCH} // 0;
    my ($ok, $err) = check_url(
        $actor_url,
        allow_insecure => $allow_insecure,
        allow_private  => $allow_insecure,
    );
    return (undef, "URL rejected: $err") unless $ok;

    # --- Fetch (size-limited; User-Agent comes from $ua->transactor->name) ---
    my $tx = $ua->build_tx(
        GET => $actor_url => {
            'Accept' => 'application/activity+json, application/ld+json',
        }
    );

    # Sign as the instance actor when configured. A failure to sign must not
    # stop the fetch: plenty of servers answer unsigned requests.
    if ($SIGNER_PEM) {
        eval {
            require FediVid::Signature;
            FediVid::Signature::sign_request($tx->req, $SIGNER_KEY_ID, $SIGNER_PEM);
            1;
        };
    }

    $tx->res->max_message_size($MAX_BYTES);
    $tx = $ua->start($tx);

    my $net_err = $tx->error;
    return (undef, 'fetch failed: ' . ($net_err->{message} // 'unknown'))
        if $net_err && !$net_err->{code};

    my $res = $tx->res;
    return (undef, 'no response from remote') unless $res;

    my $code = $res->code // 0;
    return (undef, "remote returned $code") unless $code == 200;

    my $actor = $res->json;
    return (undef, 'remote returned non-JSON') unless $actor;
    return (undef, 'actor document is not a hash') unless ref $actor eq 'HASH';

    my $actor_id = $actor->{id} // '';
    (my $actor_id_clean = $actor_id) =~ s/#.*\z//;
    return (undef, "actor id mismatch: fetched from $actor_url but id is $actor_id")
        if $actor_id_clean ne $actor_url;

    my $pk = $actor->{publicKey};
    return (undef, 'actor has no publicKey') unless ref $pk eq 'HASH';
    return (undef, 'publicKey has no publicKeyPem') unless $pk->{publicKeyPem};

    my $public_pem = $pk->{publicKeyPem};

    $db->query(
        'INSERT INTO remote_actors (url, actor, public_key, fetched_at)
              VALUES (?, ?, ?, NOW())
         ON CONFLICT (url)
         DO UPDATE SET
             actor      = EXCLUDED.actor,
             public_key = EXCLUDED.public_key,
             fetched_at = NOW()',
        $actor_url, encode_json($actor), $public_pem
    );

    return ($actor, undef);
}

1;
