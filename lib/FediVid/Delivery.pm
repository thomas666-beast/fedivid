package FediVid::Delivery;
use Mojo::Base -strict, -signatures;
use Mojo::JSON qw(encode_json);
use FediVid::Signature qw(sign_request);
use FediVid::URLGuard qw(check_url);

sub deliver ($ua, $db, $username, $inbox_url, $key_id, $private_pem, $activity) {
    return (0, 'no inbox url') unless $inbox_url;

    # The inbox URL comes from a remote actor document, so it must pass the
    # same guard as any other remote fetch (no private/loopback addresses).
    my $allow_insecure = $ENV{FEDIVID_ALLOW_INSECURE_FETCH} // 0;
    my ($url_ok, $url_err) = check_url(
        $inbox_url,
        allow_insecure => $allow_insecure,
        allow_private  => $allow_insecure,
    );
    return (0, "inbox URL rejected: $url_err") unless $url_ok;

    my $body = encode_json($activity);

    my $tx = $ua->build_tx(POST => $inbox_url);
    $tx->req->headers->content_type('application/activity+json');
    $tx->req->body($body);
    sign_request($tx->req, $key_id, $private_pem);

    $tx = $ua->start($tx);

    my $net_err = $tx->error;
    return (0, 'delivery failed: ' . ($net_err->{message} // 'unknown error'))
        if $net_err && !$net_err->{code};

    my $res = $tx->res;
    return (0, 'no response from remote') unless $res;

    my $code = $res->code // 0;
    my $ok = $code >= 200 && $code < 300;

    # Record the outbound activity regardless of delivery outcome.
    if ($activity->{id}) {
        $db->query(
            'INSERT INTO outbox_activities (username, activity, activity_id)
                  VALUES (?, ?, ?)
             ON CONFLICT (activity_id) DO NOTHING',
            $username, $body, $activity->{id}
        );
    }

    return $ok ? (1, undef) : (0, "remote returned $code");
}

1;
